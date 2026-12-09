import Foundation
import MacalKit

/// Everything the app talks to for mail, created in one place.
struct MailBackend {
    let library: any MailLibrary
    let sync: any MailSyncEngine
    let accounts: any AccountRepository
    let credentials: any CredentialStore
    let actions: any MailActions
    let outbox: any MailOutbox
    /// Sends that went out but whose Sent copy could not be filed.
    let outboxWarnings: MailOutboxWarnings
    /// Reads and answers invitations; nil without a mail store.
    let invitations: InvitationService?
    /// Set when the local mail store could not be opened; the app then runs without mail data.
    let startupError: String?

    static func live() -> MailBackend {
        do {
            let environment = try MacalEnvironment.liveWithActions()
            return MailBackend(
                library: environment.library, sync: environment.sync,
                accounts: environment.accounts, credentials: environment.credentials,
                actions: environment.actions, outbox: environment.outbox,
                outboxWarnings: environment.outboxWarnings, invitations: environment.invitations, startupError: nil)
        } catch {
            let engine = NoMailEngine()
            return MailBackend(
                library: engine, sync: engine,
                accounts: FileAccountRepository(), credentials: KeychainCredentialStore(),
                actions: engine, outbox: engine, outboxWarnings: MailOutboxWarnings(), invitations: nil,
                startupError: "Macal could not open its mail store: \(error.localizedDescription)")
        }
    }
}

/// Used only when the mail store fails to open: no folders, no messages, no sync.
nonisolated struct NoMailEngine: MailLibrary, MailSyncEngine, MailActions, MailOutbox {
    struct Unavailable: LocalizedError {
        var errorDescription: String? { "The mail store is not available." }
    }

    func folders(accountID: UUID) -> AsyncStream<[MailFolder]> { Self.single([]) }
    func unseenCounts() -> AsyncStream<[String: Int]> { Self.single([:]) }
    func messages(folderID: String, limit: Int) -> AsyncStream<[MessageSummary]> { Self.single([]) }
    func messages(role: FolderRole, limit: Int) -> AsyncStream<[MessageSummary]> { Self.single([]) }
    func content(of message: MessageSummary) async throws -> MessageContent { throw Unavailable() }
    func attachmentData(of message: MessageSummary, index: Int) async throws -> Data { throw Unavailable() }
    func addressSuggestions(matching query: String, limit: Int) async -> [EmailAddress] { [] }
    func search(_ query: SearchQuery, limit: Int) -> AsyncStream<[MessageSummary]> { Self.single([]) }
    func searchServer(_ query: SearchQuery, limit: Int) async throws -> [MessageSummary] { throw Unavailable() }
    func messages(fromAddresses: Set<String>, since: Date, limit: Int) -> AsyncStream<[MessageSummary]> {
        Self.single([])
    }

    func start() async {}
    func stop() async {}
    func accountsChanged() async {}
    func syncNow(accountID: UUID?) async {}
    func loadOlder(folderID: String) async {}
    func states() -> AsyncStream<[UUID: AccountSyncState]> { Self.single([:]) }

    func perform(_ action: MessageAction, on messages: [MessageSummary]) async throws { throw Unavailable() }
    func canPerform(_ action: MessageAction, on message: MessageSummary) -> Bool { false }
    func send(_ message: OutgoingMessage, from accountID: UUID) async throws { throw Unavailable() }
    func draft(_ kind: DraftKind, of message: MessageSummary) async throws -> OutgoingMessage { throw Unavailable() }
    func saveDraft(_ message: OutgoingMessage, from accountID: UUID, replacing previous: DraftHandle?) async throws -> DraftHandle {
        throw Unavailable()
    }
    func deleteDraft(_ handle: DraftHandle) async throws { throw Unavailable() }

    /// Emits one value and stays open, like a real stream that has not changed yet.
    private static func single<T: Sendable>(_ value: T) -> AsyncStream<T> {
        AsyncStream { continuation in continuation.yield(value) }
    }
}
