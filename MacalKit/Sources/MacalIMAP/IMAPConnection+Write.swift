import Foundation
import MacalCore
import NIOCore
import NIOIMAP

/// The server-changing commands. Internal on purpose: other modules reach them only through
/// `IMAPWriteConnection`, which only `connectForWriting` hands out, and every method also
/// refuses to run on a connection that was not opened for writing.
extension IMAPConnection {
    /// UIDs per UID STORE / COPY / MOVE / EXPUNGE command, so command lines stay short.
    static let writeChunkSize = 500
    /// How often `idle` polls with NOOP when the server lacks IDLE.
    static let noopPollInterval: Duration = .seconds(15)

    func requireWritable() throws {
        guard allowsWrites else {
            throw IMAPError.commandFailed(command: "write", message: "This IMAP session is read-only.")
        }
    }

    func store(_ change: FlagChange, uids: [UInt32], in folderPath: String) async throws {
        try requireWritable()
        let chunks = try Self.uidChunks(uids)
        let (flags, add) = switch change {
        case .add(let flags): (Self.flagList(flags), true)
        case .remove(let flags): (Self.flagList(flags), false)
        }
        guard !chunks.isEmpty, !flags.isEmpty else { return }
        try await serialized {
            _ = try await select(folderPath)
            for ranges in chunks {
                let data: StoreData = .flags(add ? .add(silent: true, list: flags) : .remove(silent: true, list: flags))
                _ = try await sendOK(.uidStore(Self.uidSet(ranges), [], data), name: "UID STORE")
            }
        }
    }

    func move(uids: [UInt32], from folderPath: String, to destinationPath: String) async throws {
        try requireWritable()
        let chunks = try Self.uidChunks(uids)
        guard !chunks.isEmpty, folderPath != destinationPath else { return }
        try await serialized {
            let useMove = capabilities.contains(.move)
            guard useMove || capabilities.contains(.uidPlus) else {
                throw IMAPError.commandFailed(
                    command: "MOVE",
                    message: "The server supports neither MOVE nor UIDPLUS, so messages cannot be moved without risking other messages."
                )
            }
            _ = try await select(folderPath)
            let destination = Self.mailboxName(destinationPath)
            for ranges in chunks {
                let set = Self.uidSet(ranges)
                if useMove {
                    _ = try await sendOK(.uidMove(set, destination), name: "UID MOVE")
                } else {
                    _ = try await sendOK(.uidCopy(set, destination), name: "UID COPY")
                    try await deleteExactly(set)
                }
            }
        }
    }

    func expunge(uids: [UInt32], in folderPath: String) async throws {
        try requireWritable()
        let chunks = try Self.uidChunks(uids)
        guard !chunks.isEmpty else { return }
        try await serialized {
            guard capabilities.contains(.uidPlus) else {
                throw IMAPError.commandFailed(
                    command: "UID EXPUNGE",
                    message: "The server does not support UIDPLUS, so single messages cannot be expunged safely."
                )
            }
            _ = try await select(folderPath)
            for ranges in chunks {
                try await deleteExactly(Self.uidSet(ranges))
            }
        }
    }

    /// \Deleted, then UID EXPUNGE of the same set. Never a plain EXPUNGE.
    private func deleteExactly(_ set: LastCommandSet<UID>) async throws {
        _ = try await sendOK(.uidStore(set, [], .flags(.add(silent: true, list: [.deleted]))), name: "UID STORE")
        _ = try await sendOK(.uidExpunge(set), name: "UID EXPUNGE")
    }

    func append(_ rawMessage: Data, to folderPath: String, flags: MessageFlags, date: Date?) async throws -> UInt32? {
        try requireWritable()
        let command = try Self.appendCommand(rawMessage, to: folderPath, flags: flags, date: date)
        return try await serialized {
            let reply = try await sendOK(command, name: "APPEND")
            if case .uidAppend(let code) = reply.text.code {
                return code.uids.set.first?.rawValue
            }
            return nil
        }
    }

    func createFolder(_ path: String) async throws {
        try requireWritable()
        let encoded = ModifiedUTF7.mailboxPath(path)
        try await serialized {
            _ = try await sendOK(.create(Self.mailboxName(encoded), []), name: "CREATE")
        }
    }

    func deleteFolder(_ path: String) async throws {
        try requireWritable()
        let encoded = ModifiedUTF7.mailboxPath(path)
        guard encoded.uppercased() != "INBOX" else {
            throw IMAPError.commandFailed(command: "DELETE", message: "INBOX cannot be deleted.")
        }
        try await serialized {
            if opened?.path == encoded {
                // Leave the folder first. UNSELECT never expunges (CLOSE would).
                if capabilities.contains(.unselect) {
                    _ = try await send(.unselect, name: "UNSELECT")
                }
                opened = nil
            }
            defer { if opened?.path == encoded { opened = nil } }
            _ = try await sendOK(.delete(Self.mailboxName(encoded)), name: "DELETE")
        }
    }

    func idle(in folderPath: String, timeout: Duration) async throws -> Bool {
        try requireWritable()
        return try await serialized {
            // IDLE changes nothing, so a folder already open either way is used as it is.
            if opened?.path != folderPath {
                _ = try await examine(folderPath)
            }
            isIdling = true
            idleInterruptRequested = false
            defer {
                isIdling = false
                idleInterruptRequested = false
            }
            // Someone queued up before the wait started: just check once.
            if hasWaiters || timeout <= .zero {
                let reply = try await sendOK(.noop, name: "NOOP")
                return reply.responses.contains(where: IMAPResponseHandler.isMailboxChange)
            }
            if capabilities.contains(.idle) {
                let reply = try await sendIdle(duration: TimeAmount(timeout))
                guard reply.isOK else {
                    throw IMAPError.commandFailed(command: "IDLE", message: reply.text.text)
                }
                return reply.responses.contains(where: IMAPResponseHandler.isMailboxChange)
            }
            return try await pollWithNOOP(timeout: timeout)
        }
    }

    private func pollWithNOOP(timeout: Duration) async throws -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while true {
            let reply = try await sendOK(.noop, name: "NOOP")
            if reply.responses.contains(where: IMAPResponseHandler.isMailboxChange) { return true }
            if idleInterruptRequested || clock.now >= deadline { return false }
            let next = min(deadline, clock.now + Self.noopPollInterval)
            while clock.now < next, !idleInterruptRequested {
                try await Task.sleep(for: min(.milliseconds(250), next - clock.now))
            }
        }
    }

    // MARK: - Encoding helpers

    /// Sorted, de-duplicated UIDs as ranges, at most `writeChunkSize` UIDs per chunk.
    /// UID 0 does not exist; passing it is a caller bug and fails before anything is sent.
    static func uidChunks(_ uids: [UInt32]) throws -> [[ClosedRange<UInt32>]] {
        guard !uids.contains(0) else {
            throw IMAPError.protocolError("UID 0 is not a valid message UID.")
        }
        let sorted = Array(Set(uids)).sorted()
        return stride(from: 0, to: sorted.count, by: writeChunkSize).map { start in
            ranges(from: sorted[start..<min(start + writeChunkSize, sorted.count)])
        }
    }

    static func flagList(_ flags: MessageFlags) -> [Flag] {
        var result: [Flag] = []
        if flags.contains(.seen) { result.append(.seen) }
        if flags.contains(.answered) { result.append(.answered) }
        if flags.contains(.flagged) { result.append(.flagged) }
        if flags.contains(.deleted) { result.append(.deleted) }
        if flags.contains(.draft) { result.append(.draft) }
        return result
    }

    /// APPEND as a custom command so the message literal follows the server's capabilities:
    /// `{n+}` with LITERAL+ (or LITERAL- up to 4096 bytes), otherwise a synchronizing `{n}`
    /// that waits for the server's "+". (swift-nio-imap's own APPEND stream always
    /// synchronizes.)
    static func appendCommand(_ rawMessage: Data, to folderPath: String, flags: MessageFlags, date: Date?) throws -> Command {
        // A literal is required. The encoder would send a short single-line string as a quoted
        // string, and no RFC 5322 message looks like that.
        let looksQuotable = rawMessage.count <= 70 && rawMessage.allSatisfy { $0 >= 0x20 && $0 <= 0x7E }
        guard !rawMessage.isEmpty, !looksQuotable else {
            throw IMAPError.protocolError("APPEND needs a complete RFC 5322 message.")
        }
        var payloads: [Command.CustomCommandPayload] = [.literal(ByteBuffer(string: folderPath))]
        let flagNames = flagList(flags).map { String($0) }
        if !flagNames.isEmpty {
            payloads.append(.verbatim(ByteBuffer(string: " (" + flagNames.joined(separator: " ") + ")")))
        }
        if let date {
            payloads.append(.verbatim(ByteBuffer(string: " \"" + internalDateString(date) + "\"")))
        }
        payloads.append(.verbatim(ByteBuffer(string: " ")))
        payloads.append(.literal(ByteBuffer(bytes: rawMessage)))
        return .custom(name: "APPEND", payloads: payloads)
    }

    /// RFC 3501 date-time, e.g. `09-Dec-2026 15:04:05 +0100`, in the current time zone.
    static func internalDateString(_ date: Date, timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = "dd-MMM-yyyy HH:mm:ss Z"
        return formatter.string(from: date)
    }
}

/// A session that may change the server. Only `NIOIMAPSessionFactory.connectForWriting`
/// creates one. Read methods behave exactly like the read-only session (EXAMINE, BODY.PEEK);
/// write methods SELECT the folder read-write first. All calls share one connection and run
/// one at a time; a call made while `idle` waits ends the wait early.
public final class IMAPWriteConnection: IMAPWriteSession {
    let connection: IMAPConnection

    public var accountID: UUID { connection.accountID }

    init(_ connection: IMAPConnection) {
        self.connection = connection
    }

    public func listFolders() async throws -> [MailFolder] {
        try await connection.listFolders()
    }

    public func status(of folderPath: String) async throws -> FolderStatus {
        try await connection.status(of: folderPath)
    }

    public func fetchSummaries(in folderPath: String, uids: ClosedRange<UInt32>) async throws -> [MessageSummary] {
        try await connection.fetchSummaries(in: folderPath, uids: uids)
    }

    public func fetchFlags(in folderPath: String, uids: ClosedRange<UInt32>) async throws -> [UInt32: MessageFlags] {
        try await connection.fetchFlags(in: folderPath, uids: uids)
    }

    public func searchUnseen(in folderPath: String) async throws -> [UInt32] {
        try await connection.searchUnseen(in: folderPath)
    }

    public func fetchRawMessage(in folderPath: String, uid: UInt32) async throws -> Data {
        try await connection.fetchRawMessage(in: folderPath, uid: uid)
    }

    public func logout() async {
        await connection.logout()
    }

    public func store(_ change: FlagChange, uids: [UInt32], in folderPath: String) async throws {
        try await connection.store(change, uids: uids, in: folderPath)
    }

    public func move(uids: [UInt32], from folderPath: String, to destinationPath: String) async throws {
        try await connection.move(uids: uids, from: folderPath, to: destinationPath)
    }

    public func expunge(uids: [UInt32], in folderPath: String) async throws {
        try await connection.expunge(uids: uids, in: folderPath)
    }

    @discardableResult
    public func append(_ rawMessage: Data, to folderPath: String, flags: MessageFlags, date: Date?) async throws -> UInt32? {
        try await connection.append(rawMessage, to: folderPath, flags: flags, date: date)
    }

    /// Accepts a server path (modified UTF-7) or a human-readable name; see `ModifiedUTF7.mailboxPath`.
    public func createFolder(_ path: String) async throws {
        try await connection.createFolder(path)
    }

    /// Accepts a server path (modified UTF-7) or a human-readable name; see `ModifiedUTF7.mailboxPath`.
    public func deleteFolder(_ path: String) async throws {
        try await connection.deleteFolder(path)
    }

    public func idle(in folderPath: String, timeout: Duration) async throws -> Bool {
        try await connection.idle(in: folderPath, timeout: timeout)
    }
}
