import Foundation
import MacalAccounts
import MacalAuth
import MacalCore
import MacalIMAP
import MacalSMTP

/// Wires the default implementations for the app.
public enum MacalEnvironment {
    /// The mail library, sync engine, account repository and credential store, sharing one
    /// IMAP session pool. Data lives in `~/Library/Application Support/Macal/`
    /// (`accounts.json`, `mail.sqlite`, `bodies/`), secrets in the Keychain.
    /// Same objects as `liveWithActions()` without actions and sending; call only one of them.
    public static func live() throws -> (
        library: any MailLibrary,
        sync: any MailSyncEngine,
        accounts: any AccountRepository,
        credentials: any CredentialStore
    ) {
        let all = try liveWithActions()
        return (all.library, all.sync, all.accounts, all.credentials)
    }

    /// Everything `live()` returns plus mail actions and sending. Actions and sent copies use
    /// one IMAP write session per account (separate from the sync sessions); sending uses
    /// `SMTPClient`, and Microsoft Graph for Microsoft accounts whose SMTP sign-in is refused.
    /// `outboxWarnings.stream()` reports sends that went out but whose Sent copy failed.
    /// `invitations` reads and answers invitations; answers are kept in `UserDefaults.standard`.
    public static func liveWithActions() throws -> (
        library: any MailLibrary,
        sync: any MailSyncEngine,
        accounts: any AccountRepository,
        credentials: any CredentialStore,
        actions: any MailActions,
        outbox: any MailOutbox,
        outboxWarnings: MailOutboxWarnings,
        invitations: InvitationService
    ) {
        let accounts = FileAccountRepository()
        let credentials = KeychainCredentialStore()
        let provider = DefaultCredentialProvider(store: credentials)
        let store = try MailStore()
        let imap = NIOIMAPSessionFactory()
        let sync = DefaultMailSyncEngine(
            accounts: accounts, credentials: provider, sessionFactory: imap, store: store,
            networkConditions: NetworkPathMonitor(), idleSessions: imap
        )
        let library = GRDBMailLibrary(store: store, accounts: accounts, sessionPool: sync.sessionPool)
        let writeSessions = MailWriteSessionPool(sessionFactory: imap, credentials: provider)
        let actions = DefaultMailActions(
            store: store, accounts: accounts, writeSessions: writeSessions, refresher: sync
        )
        let outbox = DefaultMailOutbox(
            accounts: accounts, credentials: provider, store: store, library: library,
            writeSessions: writeSessions, smtp: SMTPClient(),
            graph: MicrosoftGraphMailSender(store: credentials), refresher: sync
        )
        let invitations = InvitationService(store: store, library: library, accounts: accounts, outbox: outbox)
        return (library, sync, accounts, credentials, actions, outbox, outbox.warnings, invitations)
    }
}
