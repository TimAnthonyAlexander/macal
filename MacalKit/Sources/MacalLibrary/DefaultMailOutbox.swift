import Foundation
import MacalCore
import MacalIMAP
import MacalMIME
import MacalSMTP
import Synchronization

/// A problem after a message was sent successfully. The message went out; only a side
/// step failed, so `send` did not throw.
public struct MailOutboxWarning: Sendable, Hashable {
    public enum Kind: Sendable, Hashable {
        /// APPEND of the sent copy to the Sent folder failed. `reason` is the error text.
        case sentCopyFailed(reason: String)
        /// The account has no Sent folder in the cache, so no copy was filed.
        case noSentFolder
        /// A saved draft (an older version after a save, or a discarded one) was left on the
        /// server: several messages matched its Message-ID, or removing it failed.
        case draftNotRemoved(reason: String)
    }

    public var accountID: UUID
    public var subject: String
    /// Message-ID of the sent message, without angle brackets.
    public var messageID: String
    public var kind: Kind

    public init(accountID: UUID, subject: String, messageID: String, kind: Kind) {
        self.accountID = accountID
        self.subject = subject
        self.messageID = messageID
        self.kind = kind
    }

    /// One sentence for the UI.
    public var message: String {
        switch kind {
        case .sentCopyFailed(let reason):
            "“\(subject)” was sent, but no copy could be saved to the Sent folder: \(reason)"
        case .noSentFolder:
            "“\(subject)” was sent, but this account has no Sent folder, so no copy was saved."
        case .draftNotRemoved(let reason):
            subject.isEmpty
                ? "A saved draft could not be removed from the Drafts folder: \(reason)"
                : "An older copy of the draft “\(subject)” could not be removed from the Drafts folder: \(reason)"
        }
    }
}

public enum MailOutboxError: Error, Sendable, Hashable, LocalizedError {
    /// The account has no Drafts folder in the cache (not synced yet, or none on the server).
    case noDraftsFolder
    /// A draft handle points at a folder that is not the account's Drafts folder.
    case notInDraftsFolder(String)
    /// The account's IMAP session cannot save or delete drafts.
    case draftsUnsupported

    public var errorDescription: String? {
        switch self {
        case .noDraftsFolder: "This account has no Drafts folder, so the draft could not be saved."
        case .notInDraftsFolder(let path): "“\(path)” is not this account's Drafts folder, so nothing was deleted there."
        case .draftsUnsupported: "This account's mail server connection cannot save drafts."
        }
    }
}

/// Broadcasts `MailOutboxWarning`s to every subscriber. Each stream gets the warnings
/// emitted after it was created.
public final class MailOutboxWarnings: Sendable {
    private let subscribers = Mutex<[UUID: AsyncStream<MailOutboxWarning>.Continuation]>([:])

    public init() {}

    public func stream() -> AsyncStream<MailOutboxWarning> {
        let key = UUID()
        let (stream, continuation) = AsyncStream.makeStream(of: MailOutboxWarning.self, bufferingPolicy: .bufferingNewest(20))
        subscribers.withLock { $0[key] = continuation }
        continuation.onTermination = { [weak self] _ in
            self?.subscribers.withLock { _ = $0.removeValue(forKey: key) }
        }
        return stream
    }

    func emit(_ warning: MailOutboxWarning) {
        subscribers.withLock { subscribers in
            for continuation in subscribers.values { continuation.yield(warning) }
        }
    }
}

/// `MailOutbox` over SMTP, Microsoft Graph and the account's IMAP write session.
///
/// Transport: password accounts use SMTP. Microsoft accounts try SMTP first; when SMTP
/// refuses the sign-in (`SMTPError.authenticationFailed`, i.e. before MAIL FROM, so nothing
/// was sent) the message goes through Graph, and after one successful Graph send the account
/// is recorded in the store's `accountTransport` table so later sends skip SMTP.
///
/// Sent copy: after an SMTP send the raw message is APPENDed with \Seen to the account's
/// Sent folder, except on Gmail (which files sent mail itself). Graph saves to Sent Items
/// itself. A failed APPEND does not fail the send; it is reported on `warnings`.
public final class DefaultMailOutbox: MailOutbox, MailSendTransportSettings {
    public let warnings: MailOutboxWarnings

    private let accounts: any AccountRepository
    private let credentials: any CredentialProvider
    private let store: MailStore
    private let library: GRDBMailLibrary
    private let writeSessions: MailWriteSessionPool
    private let smtp: any MailSender
    private let graph: any MailSender
    private let refresher: (any MailFolderRefresher)?
    /// Accounts known to send through Graph, in memory in front of the store's table.
    private let graphAccounts = Mutex<Set<UUID>>([])

    /// - Parameters:
    ///   - library: Source of raw messages for drafts (cached body or download).
    ///   - smtp: Usually `SMTPClient()`.
    ///   - graph: Usually `MicrosoftGraphMailSender(store: <the Keychain credential store>)`.
    ///   - refresher: Syncs the Sent folder after a send (pass the sync engine).
    public init(
        accounts: any AccountRepository, credentials: any CredentialProvider, store: MailStore,
        library: GRDBMailLibrary, writeSessions: MailWriteSessionPool,
        smtp: any MailSender, graph: any MailSender, refresher: (any MailFolderRefresher)?,
        warnings: MailOutboxWarnings = MailOutboxWarnings()
    ) {
        self.accounts = accounts
        self.credentials = credentials
        self.store = store
        self.library = library
        self.writeSessions = writeSessions
        self.smtp = smtp
        self.graph = graph
        self.refresher = refresher
        self.warnings = warnings
    }

    // MARK: - Send

    enum Transport: Sendable {
        case smtp, graph
    }

    public func send(_ message: OutgoingMessage, from accountID: UUID) async throws {
        let account = try account(accountID)
        var message = message
        message.from = account.fromAddress
        let built = try MessageBuilder.build(message, messageIDDomain: Self.domain(of: message.from.address))
        let credential = try await credentials.validCredential(for: account)
        let transport = try await transmit(built, account: account, credential: credential)

        let sent = try? await store.storedFolders(accountID: account.id)
            .first { $0.folder.role == .sent && $0.folder.isSelectable }?.folder
        if transport == .smtp && !ProviderQuirks.isGmail(account) {
            await fileSentCopy(built, subject: message.subject, in: sent, account: account)
        }
        if let sent, let refresher {
            let path = sent.path
            Task { await refresher.refreshFolders(accountID: accountID, paths: [path]) }
        }
    }

    /// Sends once. SMTP failures after the sign-in (MAIL FROM, RCPT, DATA) are thrown as they
    /// are: only a refused sign-in, where the server cannot have accepted the message, falls
    /// back to Graph.
    private func transmit(_ built: BuiltMessage, account: MailAccount, credential: Credential) async throws -> Transport {
        if account.auth == .microsoftOAuth, await usesGraph(account.id) {
            try await sendWithGraph(built, account: account, credential: credential)
            return .graph
        }
        do {
            try await smtp.send(
                rawMessage: built.raw, from: built.envelopeFrom, recipients: built.recipients,
                account: account, credential: credential
            )
            return .smtp
        } catch let error as SMTPError {
            guard account.auth == .microsoftOAuth, case .authenticationFailed = error else { throw error }
            try await sendWithGraph(built, account: account, credential: credential)
            graphAccounts.withLock { _ = $0.insert(account.id) }
            try? await store.setSendTransport(.microsoftGraph, accountID: account.id)
            return .graph
        }
    }

    private func sendWithGraph(_ built: BuiltMessage, account: MailAccount, credential: Credential) async throws {
        try await graph.send(
            rawMessage: built.raw, from: built.envelopeFrom, recipients: built.recipients,
            account: account, credential: credential
        )
    }

    public func sendsThroughMicrosoftGraph(accountID: UUID) async -> Bool {
        await usesGraph(accountID)
    }

    public func setSendsThroughMicrosoftGraph(accountID: UUID) async throws {
        try await store.setSendTransport(.microsoftGraph, accountID: accountID)
        graphAccounts.withLock { _ = $0.insert(accountID) }
    }

    private func usesGraph(_ accountID: UUID) async -> Bool {
        if graphAccounts.withLock({ $0.contains(accountID) }) { return true }
        guard (try? await store.sendTransport(accountID: accountID)) == .microsoftGraph else { return false }
        graphAccounts.withLock { _ = $0.insert(accountID) }
        return true
    }

    private func fileSentCopy(_ built: BuiltMessage, subject: String, in sent: MailFolder?, account: MailAccount) async {
        func warn(_ kind: MailOutboxWarning.Kind) {
            warnings.emit(MailOutboxWarning(accountID: account.id, subject: subject, messageID: built.messageID, kind: kind))
        }
        guard let sent else { return warn(.noSentFolder) }
        let raw = built.raw
        let path = sent.path
        do {
            _ = try await writeSessions.withSession(account) { session in
                try await session.append(raw, to: path, flags: [.seen], date: Date())
            }
        } catch {
            warn(.sentCopyFailed(reason: error.localizedDescription))
        }
    }

    /// The domain of an address, for the Message-ID. Empty if there is none; MessageBuilder
    /// then falls back on its own.
    static func domain(of address: String) -> String {
        guard let at = address.lastIndex(of: "@") else { return "" }
        return String(address[address.index(after: at)...]).trimmingCharacters(in: .whitespaces)
    }

    // MARK: - Drafts

    public func draft(_ kind: DraftKind, of message: MessageSummary) async throws -> OutgoingMessage {
        let account = try account(message.accountID)
        let raw = try await library.rawMessage(for: message)
        return try await Self.draft(kind, raw: raw, account: account)
    }

    /// The reply or forward with `from` set to the account's `fromAddress` and `body` holding
    /// only the signature block (or nothing); the original goes into `quoted`.
    @concurrent static func draft(_ kind: DraftKind, raw: Data, account: MailAccount) async throws -> OutgoingMessage {
        let original = try MIMEParser.parse(raw)
        let sender = account.fromAddress
        let ownAddresses = [EmailAddress(name: nil, address: account.emailAddress)]
        var draft = switch kind {
        case .reply:
            ReplyBuilder.reply(to: original, from: sender, ownAddresses: ownAddresses)
        case .replyAll:
            ReplyBuilder.replyAll(to: original, from: sender, ownAddresses: ownAddresses)
        case .forward:
            try ReplyBuilder.forward(original, raw: raw, from: sender)
        }
        draft.body = signatureBlock(account)
        return draft
    }

    /// "\n\n-- \n" + the signature when the account has a non-empty one, else "". The leading
    /// blank lines leave room to type above it.
    static func signatureBlock(_ account: MailAccount) -> String {
        guard let signature = account.signature, !signature.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "" }
        return "\n\n-- \n" + signature
    }

    // MARK: - Saved drafts

    /// What happened to a saved draft on the server.
    enum DraftRemoval: Sendable, Hashable {
        /// \Deleted and UID EXPUNGE of exactly this UID.
        case expunged(uid: UInt32)
        /// Marked \Deleted only: without UIDPLUS a single message cannot be expunged without
        /// risking other \Deleted messages in the folder. Clients hide it; the server or the
        /// next client EXPUNGE removes it.
        case markedDeleted(uid: UInt32)
        /// No message with that UID (handle current) or Message-ID: already gone.
        case notFound
        /// More than one message has the Message-ID; none was touched.
        case ambiguous(count: Int)
    }

    public func saveDraft(_ message: OutgoingMessage, from accountID: UUID, replacing previous: DraftHandle?) async throws -> DraftHandle {
        let account = try account(accountID)
        guard let drafts = try await draftsFolder(account.id) else { throw MailOutboxError.noDraftsFolder }
        var message = message
        message.from = account.fromAddress
        let built = try MessageBuilder.build(message, messageIDDomain: Self.domain(of: message.from.address), includingBcc: true)
        let raw = built.raw
        let path = drafts.path
        let appended = try await writeSessions.withSession(account) { session -> (uidValidity: UInt32, uid: UInt32)? in
            guard let session = session as? any IMAPDraftSession else { throw MailOutboxError.draftsUnsupported }
            return try await session.appendReportingUID(raw, to: path, flags: [.draft, .seen], date: Date())
        }
        let handle = DraftHandle(
            accountID: account.id, folderPath: path, uid: appended?.uid, uidValidity: appended?.uidValidity,
            messageID: built.messageID
        )

        var refreshed: [UUID: Set<String>] = [account.id: [path]]
        if let previous, previous != handle {
            // The new version is saved: a failure to remove the old one must not make the
            // caller keep the old handle, so it is a warning, not an error.
            do {
                let previousAccount = try self.account(previous.accountID)
                let paths = try await removeDraft(previous, account: previousAccount, subject: message.subject)
                refreshed[previousAccount.id, default: []].formUnion(paths)
            } catch {
                warnDraftNotRemoved(previous, subject: message.subject, reason: error.localizedDescription)
            }
        }
        refresh(refreshed)
        return handle
    }

    public func deleteDraft(_ handle: DraftHandle) async throws {
        let account = try account(handle.accountID)
        let paths = try await removeDraft(handle, account: account, subject: "")
        refresh([account.id: paths])
    }

    /// Removes one saved draft. Only ever in the account's Drafts folder and only ever one
    /// message: by UID when the handle's UIDVALIDITY is current and the server has UIDPLUS,
    /// otherwise the single message with the handle's Message-ID. Several matches remove
    /// nothing and emit a warning. On Gmail, which moves a deleted draft to [Gmail]/Trash, the
    /// copy there (exactly one match by Message-ID) is expunged too. Returns the folder paths
    /// that changed.
    private func removeDraft(_ handle: DraftHandle, account: MailAccount, subject: String) async throws -> Set<String> {
        let folders = try await store.storedFolders(accountID: account.id).map(\.folder)
        guard folders.contains(where: { $0.path == handle.folderPath && $0.role == .drafts }) else {
            throw MailOutboxError.notInDraftsFolder(handle.folderPath)
        }
        let removal = try await writeSessions.withSession(account) { session in
            guard let session = session as? any IMAPDraftSession else { throw MailOutboxError.draftsUnsupported }
            return try await Self.removeExactlyOne(handle, in: session)
        }
        var changed: Set<String> = [handle.folderPath]
        switch removal {
        case .ambiguous(let count):
            warnDraftNotRemoved(handle, subject: subject, reason: "\(count) messages have its Message-ID, so none was deleted.")
            return changed
        case .notFound:
            return changed
        case .expunged, .markedDeleted:
            break
        }
        if ProviderQuirks.isGmail(account),
           let trash = folders.first(where: { $0.role == .trash && $0.isSelectable }), trash.path != handle.folderPath {
            let trashPath = trash.path
            let messageID = handle.messageID
            // Best effort: the draft is already out of Drafts; a copy left in Trash expires there.
            let purged = try? await writeSessions.withSession(account) { session -> Bool in
                guard let session = session as? any IMAPDraftSession, await session.supportsUIDPlus() else { return false }
                let uids = try await session.uids(withMessageID: messageID, in: trashPath)
                guard uids.count == 1 else { return false }
                try await session.expunge(uids: uids, in: trashPath)
                return true
            }
            if purged == true { changed.insert(trashPath) }
        }
        return changed
    }

    static func removeExactlyOne(_ handle: DraftHandle, in session: any IMAPDraftSession) async throws -> DraftRemoval {
        let path = handle.folderPath
        let uidPlus = await session.supportsUIDPlus()
        if uidPlus, let uid = handle.uid, uid != 0, let known = handle.uidValidity,
           try await session.uidValidity(of: path) == known {
            try await session.expunge(uids: [uid], in: path)
            return .expunged(uid: uid)
        }
        let matches = try await session.uids(withMessageID: handle.messageID, in: path)
        guard let uid = matches.first else { return .notFound }
        guard matches.count == 1 else { return .ambiguous(count: matches.count) }
        if uidPlus {
            try await session.expunge(uids: [uid], in: path)
            return .expunged(uid: uid)
        }
        try await session.store(.add(.deleted), uids: [uid], in: path)
        return .markedDeleted(uid: uid)
    }

    private func draftsFolder(_ accountID: UUID) async throws -> MailFolder? {
        try await store.storedFolders(accountID: accountID)
            .first { $0.folder.role == .drafts && $0.folder.isSelectable }?.folder
    }

    private func warnDraftNotRemoved(_ handle: DraftHandle, subject: String, reason: String) {
        warnings.emit(MailOutboxWarning(
            accountID: handle.accountID, subject: subject, messageID: handle.messageID, kind: .draftNotRemoved(reason: reason)
        ))
    }

    private func refresh(_ paths: [UUID: Set<String>]) {
        guard let refresher else { return }
        for (accountID, folders) in paths where !folders.isEmpty {
            let sorted = folders.sorted()
            Task { await refresher.refreshFolders(accountID: accountID, paths: sorted) }
        }
    }

    // MARK: - Helpers

    private func account(_ id: UUID) throws -> MailAccount {
        guard let account = try accounts.allAccounts().first(where: { $0.id == id }) else {
            throw MailLibraryError.accountNotFound(id)
        }
        return account
    }
}
