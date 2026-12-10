import Foundation
import MacalCore
import NIOCore
import NIOIMAP
import NIOPosix
import NIOSSL

/// Opens authenticated IMAP sessions over NIOPosix + NIOSSL.
public struct NIOIMAPSessionFactory: IMAPSessionFactory {
    public var connectTimeout: Duration
    public var commandTimeout: Duration
    private let group: any EventLoopGroup

    public init(
        connectTimeout: Duration = .seconds(30),
        commandTimeout: Duration = .seconds(30),
        eventLoopGroup: any EventLoopGroup = MultiThreadedEventLoopGroup.singleton
    ) {
        self.connectTimeout = connectTimeout
        self.commandTimeout = commandTimeout
        self.group = eventLoopGroup
    }

    /// A read-only session: `IMAPConnection` does not conform to `IMAPWriteSession`, and its
    /// internal write methods refuse to run on a connection opened here.
    public func connect(account: MailAccount, credential: Credential) async throws -> any IMAPSession {
        try await IMAPConnection.connect(
            account: account,
            credential: credential,
            group: group,
            connectTimeout: TimeAmount(connectTimeout),
            commandTimeout: TimeAmount(commandTimeout)
        )
    }
}

extension NIOIMAPSessionFactory: IMAPWriteSessionFactory {
    /// The only way to get a session that can change the server.
    public func connectForWriting(account: MailAccount, credential: Credential) async throws -> any IMAPWriteSession {
        let connection = try await IMAPConnection.connect(
            account: account,
            credential: credential,
            group: group,
            connectTimeout: TimeAmount(connectTimeout),
            commandTimeout: TimeAmount(commandTimeout),
            allowsWrites: true
        )
        return IMAPWriteConnection(connection)
    }
}

/// One authenticated IMAP connection. Read paths open folders with EXAMINE and fetch bodies
/// with BODY.PEEK, so they never change the server. Write commands (see
/// `IMAPConnection+Write.swift`) exist only on connections made by `connectForWriting` and are
/// reachable only through `IMAPWriteConnection`. Commands run one at a time in call order; the
/// actor is safe to use from any task.
public actor IMAPConnection: IMAPSession {
    public nonisolated let accountID: UUID
    /// Set only for connections made by `connectForWriting`.
    nonisolated let allowsWrites: Bool
    let channel: any Channel
    let commandTimeout: TimeAmount

    struct OpenFolder: Equatable {
        var path: String
        var uidValidity: UInt32
        /// True after SELECT, false after EXAMINE.
        var readWrite: Bool
    }

    private var tagCounter = 0
    private(set) var capabilities: [Capability] = []
    /// The folder currently open, and whether it was opened with SELECT or EXAMINE.
    var opened: OpenFolder?
    private var isClosed = false

    private var isBusy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    /// True while `idle` waits; a new call ends the wait so it never blocks other commands.
    var isIdling = false
    var idleInterruptRequested = false

    /// UID ranges at most this wide are fetched with one command; wider ones are searched first.
    static let directFetchSpan: UInt32 = 1_000
    /// UIDs per UID FETCH when a wide range is fetched in chunks.
    static let fetchChunkSize = 500

    /// The largest raw message `fetchRawMessage` accepts. Body sections arrive as streamed
    /// literals that are collected in memory; every other command may stream at most
    /// `defaultStreamLimit` bytes, so only this path can be made to allocate this much.
    static let maximumMessageSize = 256 << 20
    static let defaultStreamLimit = 1 << 20
    /// The largest non-streamed literal (a quoted or literal string inside ENVELOPE,
    /// BODYSTRUCTURE, LIST, ...). swift-nio-imap parses these whole, inside one response that
    /// must also fit in `responseBufferLimit`.
    static let literalSizeLimit = 1 << 20
    static let responseBufferLimit = 4 << 20

    private init(accountID: UUID, channel: any Channel, commandTimeout: TimeAmount, allowsWrites: Bool) {
        self.accountID = accountID
        self.channel = channel
        self.commandTimeout = commandTimeout
        self.allowsWrites = allowsWrites
    }

    // MARK: - Connect

    /// `plainTextForTesting` skips TLS on a `.tls` endpoint; only unit tests against a local
    /// fake server set it.
    static func connect(
        account: MailAccount,
        credential: Credential,
        group: any EventLoopGroup,
        connectTimeout: TimeAmount,
        commandTimeout: TimeAmount,
        allowsWrites: Bool = false,
        plainTextForTesting: Bool = false
    ) async throws -> IMAPConnection {
        let endpoint = account.imap
        let sslContext: NIOSSLContext
        do {
            sslContext = try NIOSSLContext(configuration: .makeClientConfiguration())
        } catch {
            throw IMAPError.tlsFailed(String(describing: error))
        }
        let host = endpoint.host
        let implicitTLS = endpoint.security == .tls && !plainTextForTesting

        let channel: any Channel
        do {
            channel = try await ClientBootstrap(group: group)
                .connectTimeout(connectTimeout)
                .channelOption(.socketOption(.so_keepalive), value: 1)
                .channelInitializer { channel in
                    channel.eventLoop.makeCompletedFuture {
                        let pipeline = channel.pipeline.syncOperations
                        if implicitTLS {
                            try pipeline.addHandler(NIOSSLClientHandler(context: sslContext, serverHostname: host))
                        }
                        try pipeline.addHandler(IMAPClientHandler(
                            parserOptions: ResponseParser.Options(
                                bufferLimit: responseBufferLimit,
                                // Streamed FETCH sections (BODY[], BINARY[], RFC822) are not
                                // bound by literalSizeLimit, only by this. IMAPResponseHandler
                                // applies the tighter per-command limit.
                                bodySizeLimit: UInt64(maximumMessageSize) + 1,
                                literalSizeLimit: literalSizeLimit
                            ),
                            maximumBufferSize: responseBufferLimit
                        ))
                        try pipeline.addHandler(IMAPResponseHandler())
                    }
                }
                .connect(host: host, port: endpoint.port)
                .get()
        } catch {
            throw IMAPError.connectionFailed(String(describing: error))
        }

        let connection = IMAPConnection(
            accountID: account.id,
            channel: channel,
            commandTimeout: commandTimeout,
            allowsWrites: allowsWrites
        )
        do {
            try await connection.open(account: account, credential: credential, sslContext: sslContext)
            return connection
        } catch {
            await connection.close()
            throw error
        }
    }

    private func open(account: MailAccount, credential: Credential, sslContext: NIOSSLContext) async throws {
        let greeting = try await waitForGreeting()
        switch greeting {
        case .bye(let text), .no(let text), .bad(let text):
            throw IMAPError.connectionClosed(text.text)
        case .preauth(let text):
            // PREAUTH on a plain connection would skip STARTTLS; refuse it.
            guard account.imap.security == .tls else { throw IMAPError.startTLSUnsupported(text.text) }
            try await refreshCapabilities()
            return
        case .ok:
            break
        }

        if account.imap.security == .startTLS {
            let reply = try await send(.startTLS, name: "STARTTLS")
            guard reply.isOK else { throw IMAPError.startTLSUnsupported(reply.text.text) }
            let host = account.imap.host
            try await channel.eventLoop.submit { [channel] in
                try channel.pipeline.syncOperations.addHandler(
                    NIOSSLClientHandler(context: sslContext, serverHostname: host),
                    position: .first
                )
            }.get()
        }

        try await refreshCapabilities()
        try await authenticate(username: account.username, credential: credential)
        try await refreshCapabilities()
    }

    private func authenticate(username: String, credential: Credential) async throws {
        let reply: IMAPReply
        switch credential {
        case .password(let password):
            reply = try await send(.login(username: username, password: password), name: "LOGIN")
        case .oauth(let tokens):
            let mechanism = AuthenticationMechanism("XOAUTH2")!
            let payload = ByteBuffer(string: XOAuth2.initialResponse(username: username, accessToken: tokens.accessToken))
            if capabilities.contains(.saslIR) {
                reply = try await send(
                    .authenticate(mechanism: mechanism, initialResponse: InitialResponse(payload)),
                    name: "AUTHENTICATE"
                )
            } else {
                reply = try await send(
                    .authenticate(mechanism: mechanism, initialResponse: nil),
                    name: "AUTHENTICATE",
                    saslResponses: [payload]
                )
            }
        }
        guard reply.isOK else {
            throw IMAPError.authenticationFailed(Self.authenticationMessage(reply))
        }
    }

    /// The tagged text plus, for XOAUTH2, the server's JSON error challenge if there was one.
    private static func authenticationMessage(_ reply: IMAPReply) -> String {
        var message = reply.text.text
        for case .authenticationChallenge(let challenge) in reply.responses where challenge.readableBytes > 0 {
            let detail = String(buffer: challenge)
            if detail.utf8.allSatisfy({ $0 >= 0x20 && $0 < 0x7F }) {
                message += " (\(detail))"
            }
        }
        return message
    }

    private func refreshCapabilities() async throws {
        let reply = try await sendOK(.capability, name: "CAPABILITY")
        for case .untagged(.capabilityData(let list)) in reply.responses {
            capabilities = list
        }
    }

    // MARK: - IMAPSession

    public func listFolders() async throws -> [MailFolder] {
        try await serialized {
            let root = MailboxName([])
            let pattern = MailboxPatterns.mailbox(ByteBuffer(string: "*"))
            var reply: IMAPReply
            if capabilities.contains(.listExtended), capabilities.contains(.specialUse) {
                reply = try await send(.list(nil, reference: root, pattern, [.specialUse]), name: "LIST")
                if !reply.isOK {
                    reply = try await sendOK(.list(nil, reference: root, pattern, []), name: "LIST")
                }
            } else {
                reply = try await sendOK(.list(nil, reference: root, pattern, []), name: "LIST")
            }
            guard reply.isOK else {
                throw IMAPError.commandFailed(command: "LIST", message: reply.text.text)
            }

            var seen = Set<String>()
            var candidates: [FolderCandidate] = []
            for case .untagged(.mailboxData(.list(let info))) in reply.responses {
                let path = String(decoding: info.path.name.bytes, as: UTF8.self)
                guard seen.insert(path).inserted else { continue }
                candidates.append(FolderCandidate(
                    path: path,
                    delimiter: info.path.pathSeparator.map(String.init),
                    attributes: info.attributes.map { String($0) }
                ))
            }
            let roles = FolderRoleResolver.resolve(candidates)
            return zip(candidates, roles).map { candidate, role in
                MailFolder(
                    accountID: accountID,
                    path: candidate.path,
                    displayName: candidate.displayName,
                    delimiter: candidate.delimiter,
                    role: role,
                    isSelectable: candidate.isSelectable
                )
            }
        }
    }

    public func status(of folderPath: String) async throws -> FolderStatus {
        try await serialized {
            try await leaveIfOpen(folderPath)
            let reply = try await sendOK(
                .status(Self.mailboxName(folderPath), [.uidValidity, .uidNext, .messageCount, .unseenCount]),
                name: "STATUS"
            )
            for case .untagged(.mailboxData(.status(_, let status))) in reply.responses {
                return FolderStatus(
                    uidValidity: status.uidValidity.map { UInt32($0) } ?? 0,
                    uidNext: status.nextUID?.rawValue ?? 0,
                    messageCount: status.messageCount ?? 0,
                    unseenCount: status.unseenCount ?? 0
                )
            }
            throw IMAPError.protocolError("STATUS returned no data for the folder.")
        }
    }

    public func fetchSummaries(in folderPath: String, uids: ClosedRange<UInt32>) async throws -> [MessageSummary] {
        try await serialized {
            let uidValidity = try await examine(folderPath)
            return try await fetchSummaryChunks(
                try await fetchChunks(uids), in: folderPath, uidValidity: uidValidity, wanted: uids.contains)
        }
    }

    public func fetchFlags(in folderPath: String, uids: ClosedRange<UInt32>) async throws -> [UInt32: MessageFlags] {
        try await serialized {
            _ = try await examine(folderPath)
            return try await fetchFlagChunks(try await fetchChunks(uids), wanted: uids.contains)
        }
    }

    public func searchUnseen(in folderPath: String) async throws -> [UInt32] {
        try await serialized {
            _ = try await examine(folderPath)
            let reply = try await sendOK(.uidSearch(key: .unseen), name: "UID SEARCH")
            var result = Set<UInt32>()
            for case .untagged(.mailboxData(.search(let identifiers, _))) in reply.responses {
                for identifier in identifiers { result.insert(identifier.rawValue) }
            }
            return result.sorted()
        }
    }

    public func fetchRawMessage(in folderPath: String, uid: UInt32) async throws -> Data {
        try await serialized {
            _ = try await examine(folderPath)
            let reply = try await sendOK(
                .uidFetch(Self.uidSet([uid...uid]), [.uid, .bodySection(peek: true, .complete, nil)], []),
                name: "UID FETCH",
                streamLimit: Self.maximumMessageSize
            )
            for message in FetchAssembler.messages(from: reply.responses) where message.uid == uid {
                for (kind, bytes) in message.sections where kind.sectionSpecifier == .complete && kind.offset == nil {
                    return bytes.dataWithoutCopy()
                }
            }
            throw IMAPError.commandFailed(command: "UID FETCH", message: "No message with UID \(uid) in \(folderPath).")
        }
    }

    public func logout() async {
        await serialized {
            guard !isClosed else { return }
            _ = try? await send(.logout, name: "LOGOUT", timeout: .seconds(5))
            await close()
        }
    }

    // MARK: - Folder state

    /// EXAMINEs the folder unless it is already open read-only. Read paths always use this, so a
    /// folder a write left SELECTed is re-opened with EXAMINE. Returns its UIDVALIDITY.
    func examine(_ path: String) async throws -> UInt32 {
        try await openFolder(path, readWrite: false)
    }

    /// SELECTs the folder (read-write) unless it is already open that way. Only write commands
    /// call this. Returns its UIDVALIDITY.
    func select(_ path: String) async throws -> UInt32 {
        try requireWritable()
        return try await openFolder(path, readWrite: true)
    }

    private func openFolder(_ path: String, readWrite: Bool) async throws -> UInt32 {
        if let opened, opened.path == path, opened.readWrite == readWrite { return opened.uidValidity }
        opened = nil
        let name = readWrite ? "SELECT" : "EXAMINE"
        let mailbox = Self.mailboxName(path)
        let reply = try await sendOK(readWrite ? .select(mailbox, []) : .examine(mailbox, []), name: name)
        var uidValidity: UInt32?
        for case .untagged(.conditionalState(.ok(let text))) in reply.responses {
            if case .uidValidity(let value) = text.code { uidValidity = UInt32(value) }
        }
        guard let uidValidity else {
            throw IMAPError.protocolError("\(name) \(path) returned no UIDVALIDITY.")
        }
        if readWrite, case .readOnly = reply.text.code {
            // The folder is open, but read-only: keep it as an EXAMINEd folder.
            opened = OpenFolder(path: path, uidValidity: uidValidity, readWrite: false)
            throw IMAPError.commandFailed(command: "SELECT", message: "\(path) can only be opened read-only.")
        }
        opened = OpenFolder(path: path, uidValidity: uidValidity, readWrite: readWrite)
        return uidValidity
    }

    /// Leaves `path` if it is the open folder. STATUS on the selected mailbox can return the
    /// counts from when it was opened (RFC 3501 6.3.10 says not to send it there), which made
    /// unread counts jump back after marking messages read. UNSELECT never expunges; without
    /// it, CLOSE is only safe on an EXAMINEd folder, so a SELECTed one stays open.
    private func leaveIfOpen(_ path: String) async throws {
        guard let opened, opened.path == path else { return }
        if capabilities.contains(.unselect) {
            _ = try await sendOK(.unselect, name: "UNSELECT")
        } else if !opened.readWrite {
            _ = try await sendOK(.close, name: "CLOSE")
        } else {
            return
        }
        self.opened = nil
    }

    /// UIDs of messages larger than `size` bytes (UID SEARCH LARGER), ascending. Read-only
    /// (EXAMINE); used by the live tests to find a large message.
    func uidsOfMessages(largerThan size: Int, in folderPath: String) async throws -> [UInt32] {
        try await serialized {
            _ = try await examine(folderPath)
            let reply = try await sendOK(.uidSearch(key: .messageSizeLarger(size)), name: "UID SEARCH")
            var result = Set<UInt32>()
            for case .untagged(.mailboxData(.search(let identifiers, _))) in reply.responses {
                for identifier in identifiers { result.insert(identifier.rawValue) }
            }
            return result.sorted()
        }
    }

    /// The UID sets to fetch `uids` with: one range if it is narrow, otherwise the existing UIDs
    /// (from UID SEARCH) in chunks of `fetchChunkSize`. UID 0 is dropped; a range past UIDNEXT
    /// is fine (the server returns nothing for it).
    private func fetchChunks(_ uids: ClosedRange<UInt32>) async throws -> [[ClosedRange<UInt32>]] {
        let lower = max(uids.lowerBound, 1)
        let upper = uids.upperBound
        guard lower <= upper else { return [] }
        if upper - lower < Self.directFetchSpan { return [[lower...upper]] }
        let existing = try await searchUIDs(lower...upper)
        return stride(from: 0, to: existing.count, by: Self.fetchChunkSize).map { start in
            Self.ranges(from: existing[start..<min(start + Self.fetchChunkSize, existing.count)])
        }
    }

    /// One UID FETCH of the summary items per chunk. Keeps only UIDs for which `wanted` is true
    /// (servers may add unsolicited FETCH responses). Ascending by UID, one summary per UID.
    func fetchSummaryChunks(
        _ chunks: [[ClosedRange<UInt32>]], in folderPath: String, uidValidity: UInt32,
        wanted: (UInt32) -> Bool
    ) async throws -> [MessageSummary] {
        var byUID: [UInt32: MessageSummary] = [:]
        for ranges in chunks {
            let reply = try await sendOK(
                .uidFetch(
                    Self.uidSet(ranges),
                    [.uid, .flags, .internalDate, .rfc822Size, .envelope, .bodyStructure(extensions: true)],
                    []
                ),
                name: "UID FETCH"
            )
            for message in FetchAssembler.messages(from: reply.responses) {
                guard let uid = message.uid, wanted(uid),
                      let summary = message.summary(accountID: accountID, folderPath: folderPath, uidValidity: uidValidity)
                else { continue }
                byUID[uid] = summary
            }
        }
        return byUID.values.sorted { $0.uid < $1.uid }
    }

    /// One UID FETCH FLAGS per chunk. Keeps only UIDs for which `wanted` is true and that came
    /// with their flags.
    func fetchFlagChunks(
        _ chunks: [[ClosedRange<UInt32>]], wanted: (UInt32) -> Bool
    ) async throws -> [UInt32: MessageFlags] {
        var flags: [UInt32: MessageFlags] = [:]
        for ranges in chunks {
            let reply = try await sendOK(.uidFetch(Self.uidSet(ranges), [.uid, .flags], []), name: "UID FETCH")
            for message in FetchAssembler.messages(from: reply.responses) {
                // Servers may add unsolicited FETCH responses for other messages; keep only
                // the requested UIDs that came with their flags.
                guard let uid = message.uid, wanted(uid), message.hasFlags else { continue }
                flags[uid] = MessageMapping.flags(message.flags)
            }
        }
        return flags
    }

    private func searchUIDs(_ range: ClosedRange<UInt32>) async throws -> [UInt32] {
        let reply = try await sendOK(.uidSearch(key: .uid(Self.uidSet([range]))), name: "UID SEARCH")
        var result = Set<UInt32>()
        for case .untagged(.mailboxData(.search(let identifiers, _))) in reply.responses {
            for identifier in identifiers where range.contains(identifier.rawValue) {
                result.insert(identifier.rawValue)
            }
        }
        return result.sorted()
    }

    // MARK: - Sending

    /// Runs `body` after every earlier call on this session has finished.
    func serialized<T: Sendable>(_ body: () async throws -> T) async throws -> T {
        await acquire()
        defer { release() }
        return try await body()
    }

    private func serialized(_ body: () async -> Void) async {
        await acquire()
        defer { release() }
        await body()
    }

    private func acquire() async {
        guard isBusy else {
            isBusy = true
            return
        }
        interruptIdle()
        await withCheckedContinuation { waiters.append($0) }
    }

    /// Ends a running `idle` early so a queued command does not wait out its timeout.
    private func interruptIdle() {
        guard isIdling else { return }
        idleInterruptRequested = true
        if !isClosed {
            channel.writeAndFlush(IMAPRequest.endIdle, promise: nil)
        }
    }

    /// True if another call is waiting for this session.
    var hasWaiters: Bool { !waiters.isEmpty }

    private func release() {
        if waiters.isEmpty {
            isBusy = false
        } else {
            waiters.removeFirst().resume()
        }
    }

    private func waitForGreeting() async throws -> UntaggedStatus {
        let promise = channel.eventLoop.makePromise(of: UntaggedStatus.self)
        channel.writeAndFlush(IMAPRequest.greeting(timeout: commandTimeout, promise: promise))
            .whenFailure { promise.fail(IMAPResponseHandler.map($0)) }
        do {
            return try await promise.futureResult.get()
        } catch {
            throw markClosedIfFatal(error)
        }
    }

    func nextTag() -> Command.Tag {
        tagCounter += 1
        return Command.Tag("M\(tagCounter)")!
    }

    /// Sends IDLE and waits until the handler has sent DONE and the server answered it.
    func sendIdle(duration: TimeAmount) async throws -> IMAPReply {
        guard !isClosed else { throw IMAPError.sessionClosed }
        let promise = channel.eventLoop.makePromise(of: IMAPReply.self)
        let request = IMAPRequest.idle(nextTag(), duration: duration, timeout: commandTimeout, promise: promise)
        channel.writeAndFlush(request).whenFailure { promise.fail(IMAPResponseHandler.map($0)) }
        do {
            return try await promise.futureResult.get()
        } catch {
            throw markClosedIfFatal(error)
        }
    }

    /// Sends a command and returns its reply, whatever the tagged status. `streamLimit` caps
    /// the streamed FETCH section bytes the reply may carry; past it the connection is closed.
    func send(
        _ command: Command,
        name: String,
        saslResponses: [ByteBuffer] = [],
        timeout: TimeAmount? = nil,
        streamLimit: Int = IMAPConnection.defaultStreamLimit
    ) async throws -> IMAPReply {
        guard !isClosed else { throw IMAPError.sessionClosed }
        let tag = nextTag()
        let promise = channel.eventLoop.makePromise(of: IMAPReply.self)
        let request = IMAPRequest.command(
            TaggedCommand(tag: tag, command: command),
            saslResponses: saslResponses,
            timeout: timeout ?? commandTimeout,
            streamLimit: streamLimit,
            promise: promise
        )
        channel.writeAndFlush(request).whenFailure { promise.fail(IMAPResponseHandler.map($0)) }
        do {
            return try await promise.futureResult.get()
        } catch {
            throw markClosedIfFatal(error)
        }
    }

    /// Sends a command and throws `commandFailed` unless it completes with OK.
    func sendOK(
        _ command: Command, name: String, streamLimit: Int = IMAPConnection.defaultStreamLimit
    ) async throws -> IMAPReply {
        let reply = try await send(command, name: name, streamLimit: streamLimit)
        guard reply.isOK else {
            if name == "EXAMINE" || name == "SELECT" { opened = nil }
            throw IMAPError.commandFailed(command: name, message: reply.text.text)
        }
        return reply
    }

    /// Any transport-level failure leaves the connection unusable: close it.
    private func markClosedIfFatal(_ error: Error) -> IMAPError {
        let mapped = IMAPResponseHandler.map(error)
        switch mapped {
        case .commandFailed, .authenticationFailed:
            break
        default:
            isClosed = true
            opened = nil
            channel.close(promise: nil)
        }
        return mapped
    }

    private func close() async {
        isClosed = true
        opened = nil
        try? await channel.close().get()
    }

    // MARK: - Helpers

    static func mailboxName(_ path: String) -> MailboxName {
        MailboxName(Array(path.utf8))
    }

    static func uidSet(_ ranges: [ClosedRange<UInt32>]) -> LastCommandSet<UID> {
        let set = MessageIdentifierSet<UID>(ranges.map { MessageIdentifierRange<UID>(UID(rawValue: $0.lowerBound)...UID(rawValue: $0.upperBound)) })
        return .set(MessageIdentifierSetNonEmpty(set: set)!)
    }

    /// Collapses sorted UIDs into contiguous ranges.
    package static func ranges(from uids: ArraySlice<UInt32>) -> [ClosedRange<UInt32>] {
        var result: [ClosedRange<UInt32>] = []
        for uid in uids {
            if let last = result.last, last.upperBound != UInt32.max, last.upperBound + 1 == uid {
                result[result.count - 1] = last.lowerBound...uid
            } else {
                result.append(uid...uid)
            }
        }
        return result
    }
}
