import Foundation
import MacalKit
import Observation

/// App-wide state: the mail engine, accounts, sync states, folder lists, unseen counts,
/// the calendar store, the sidebar selection and the folder picked under Mailboxes. One instance, owned by `AppDelegate`.
@MainActor
@Observable
final class AppModel {
    let library: any MailLibrary
    let sync: any MailSyncEngine
    let accountRepository: any AccountRepository
    let credentialStore: any CredentialStore
    let actions: any MailActions
    let outbox: any MailOutbox
    let outboxWarnings: MailOutboxWarnings
    let calendarStore: CalendarStore
    /// Invitations in mail: reading, answering, the unanswered list. Nil without a mail store.
    let invitations: InvitationService?
    /// Sent messages waiting out the Undo Send delay.
    let sending: SendQueue
    /// The main window's ⌘K command palette.
    let palette = CommandPalette()

    /// The latest "sent, but no Sent copy" warning; the mail view shows it in its banner.
    private(set) var outboxNotice: MailController.Banner?

    private(set) var accounts: [MailAccount] = []
    private(set) var syncStates: [UUID: AccountSyncState] = [:]
    private(set) var foldersByAccount: [UUID: [MailFolder]] = [:]
    private(set) var unseenCounts: [String: Int] = [:]
    /// Set when `accounts.json` exists but cannot be read.
    private(set) var accountsError: String?
    /// Set when the local mail store could not be opened at launch.
    private(set) var mailStoreError: String?

    var selection: SidebarSelection {
        didSet { UserDefaults.standard.set(selection.rawValue, forKey: Self.selectionKey) }
    }

    /// The folder last picked in the Mailboxes pane, by `MailFolder.id`.
    var mailboxFolderID: String? {
        didSet { UserDefaults.standard.set(mailboxFolderID, forKey: Self.mailboxFolderKey) }
    }

    /// A message the palette or Today asked to open: the mail view of its folder selects the
    /// message once it is listed, then clears this. With `searchesFirst` it searches for `query`
    /// right away (the palette's search); otherwise only when the message is not among the
    /// loaded rows.
    var pendingMessage: PendingMessage?

    struct PendingMessage: Equatable {
        let id = UUID()
        let folderID: String
        let query: String
        let messageID: String
        var searchesFirst = true
    }

    /// Shows `message` selected in its folder under Mailboxes, without a search when it is
    /// among the folder's loaded rows.
    func open(_ message: MessageSummary) {
        let folderID = "\(message.accountID.uuidString)|\(message.folderPath)"
        pendingMessage = PendingMessage(
            folderID: folderID,
            query: TodayNavigation.searchText(locating: message) ?? "",
            messageID: message.id,
            searchesFirst: false
        )
        selection = .mailboxes
        mailboxFolderID = folderID
    }

    /// Set by the mail list while it fetches older messages; the sidebar shows activity.
    var isLoadingOlderMail = false

    /// Mail is being fetched: a sync or a page of older messages. Shown quietly in the sidebar.
    var isFetchingMail: Bool {
        isLoadingOlderMail || syncStates.values.contains(.syncing)
    }

    var isSidebarVisible: Bool {
        didSet { UserDefaults.standard.set(isSidebarVisible, forKey: Self.sidebarVisibleKey) }
    }

    /// The account whose credential the main window should ask for again.
    var reauthenticationAccount: MailAccount?
    /// Set by "Add Account…" outside Settings; the Accounts tab opens its sheet and clears it.
    var wantsAddAccount = false

    /// What each open compose window was opened for, by window value.
    @ObservationIgnored private var composeRequests: [UUID: ComposeRequest] = [:]
    /// The model of each open compose window, by window value; their drafts are saved before quitting.
    @ObservationIgnored private var openComposers: [UUID: ComposeModel] = [:]

    @ObservationIgnored private var started = false
    /// Notifications for new mail; set in `start()` when the engine reports new mail.
    @ObservationIgnored private var notifier: MailNotifier?
    @ObservationIgnored private var observers: [Task<Void, Never>] = []
    @ObservationIgnored private var folderObservers: [UUID: Task<Void, Never>] = [:]

    private static let selectionKey = "sidebar.selection"
    private static let sidebarVisibleKey = "sidebar.visible"
    private static let mailboxFolderKey = "mailboxes.folder"

    init(
        library: any MailLibrary,
        sync: any MailSyncEngine,
        accountRepository: any AccountRepository,
        credentialStore: any CredentialStore,
        actions: any MailActions,
        outbox: any MailOutbox,
        outboxWarnings: MailOutboxWarnings,
        calendarStore: CalendarStore,
        invitations: InvitationService? = nil
    ) {
        self.invitations = invitations
        self.library = library
        self.sync = sync
        self.accountRepository = accountRepository
        self.credentialStore = credentialStore
        self.actions = actions
        self.outbox = outbox
        self.outboxWarnings = outboxWarnings
        self.calendarStore = calendarStore
        self.sending = SendQueue(outbox: outbox)
        let defaults = UserDefaults.standard
        let storedSelection = defaults.string(forKey: Self.selectionKey) ?? ""
        var folderID = defaults.string(forKey: Self.mailboxFolderKey)
        if let selection = SidebarSelection(rawValue: storedSelection) {
            self.selection = selection
        } else if storedSelection.hasPrefix("folder:") {
            // Before the Mailboxes pane, a single folder was a sidebar selection.
            self.selection = .mailboxes
            folderID = String(storedSelection.dropFirst("folder:".count))
        } else {
            self.selection = .inbox
        }
        mailboxFolderID = folderID
        isSidebarVisible = defaults.object(forKey: Self.sidebarVisibleKey) as? Bool ?? true
    }

    /// The production wiring. Everything the app talks to is created here.
    static func live() -> AppModel {
        let backend = MailBackend.live()
        let model = AppModel(
            library: backend.library,
            sync: backend.sync,
            accountRepository: backend.accounts,
            credentialStore: backend.credentials,
            actions: backend.actions,
            outbox: backend.outbox,
            outboxWarnings: backend.outboxWarnings,
            calendarStore: CalendarStore(),
            invitations: backend.invitations
        )
        model.mailStoreError = backend.startupError
        return model
    }

    // MARK: Lifecycle

    /// Loads accounts, subscribes to the engine's streams and starts background sync.
    /// Never touches the Keychain, Full Disk Access or calendar permissions.
    func start() {
        guard !started else { return }
        started = true
        reloadAccounts()

        let library = library
        let sync = sync
        observers.append(Task { [weak self] in
            for await states in sync.states() {
                self?.syncStates = states
            }
        })
        observers.append(Task { [weak self] in
            for await counts in library.unseenCounts() {
                self?.unseenCounts = counts
            }
        })
        let warnings = outboxWarnings
        observers.append(Task { [weak self] in
            for await warning in warnings.stream() {
                self?.outboxNotice = MailController.Banner(text: warning.message)
            }
        })
        if let source = sync as? any NewMailSource {
            let notifier = MailNotifier(model: self)
            notifier.start(source: source)
            self.notifier = notifier
        }
        Task { await sync.start() }
    }

    func stop() async {
        notifier?.stop()
        observers.forEach { $0.cancel() }
        folderObservers.values.forEach { $0.cancel() }
        await sync.stop()
    }

    // MARK: Accounts

    func reloadAccounts() {
        do {
            accounts = try accountRepository.allAccounts()
            accountsError = nil
        } catch {
            accounts = []
            accountsError = "Macal could not read its account list: \(error.localizedDescription)"
        }
        observeFolders()
    }

    func account(withID id: UUID) -> MailAccount? {
        accounts.first { $0.id == id }
    }

    /// Saves a verified account and its credential, then tells the engine.
    func add(_ account: MailAccount, credential: Credential) async throws {
        try credentialStore.save(credential, for: account.id)
        do {
            try accountRepository.save(account)
        } catch {
            try? credentialStore.delete(for: account.id)
            throw error
        }
        reloadAccounts()
        await sync.accountsChanged()
    }

    func update(_ account: MailAccount) async throws {
        try accountRepository.save(account)
        reloadAccounts()
        await sync.accountsChanged()
    }

    /// Replaces the stored credential after the user entered a new password or signed in again.
    func replaceCredential(_ credential: Credential, for account: MailAccount) async throws {
        try credentialStore.save(credential, for: account.id)
        await sync.syncNow(accountID: account.id)
    }

    /// Removes the account, its Keychain item, and (through the engine) its cached mail.
    func remove(_ account: MailAccount) async throws {
        try accountRepository.delete(id: account.id)
        try? credentialStore.delete(for: account.id)
        reloadAccounts()
        if let id = mailboxFolderID, id.hasPrefix(account.id.uuidString) {
            mailboxFolderID = nil
        }
        await sync.accountsChanged()
    }

    // MARK: Mail

    func refresh(accountID: UUID? = nil) {
        let sync = sync
        Task { await sync.syncNow(accountID: accountID) }
    }

    func folder(withID id: String) -> MailFolder? {
        for folders in foldersByAccount.values {
            if let folder = folders.first(where: { $0.id == id }) { return folder }
        }
        return nil
    }

    /// Every account's folders with this role, in account order.
    func folders(role: FolderRole) -> [MailFolder] {
        accounts.flatMap { account in (foldersByAccount[account.id] ?? []).filter { $0.role == role } }
    }

    /// Unseen messages across every account's folders with this role.
    func unseenCount(role: FolderRole) -> Int {
        folders(role: role).reduce(0) { $0 + (unseenCounts[$1.id] ?? 0) }
    }

    // MARK: Compose

    /// Registers what a new compose window is for; open the window with the returned value.
    func registerCompose(_ request: ComposeRequest) -> UUID {
        let id = UUID()
        composeRequests[id] = request
        return id
    }

    func composeRequest(for id: UUID) -> ComposeRequest? {
        composeRequests[id]
    }

    func composeWindowOpened(_ id: UUID, model: ComposeModel) {
        openComposers[id] = model
    }

    func composeWindowClosed(_ id: UUID) {
        composeRequests[id] = nil
        openComposers[id] = nil
    }

    /// A quiet message in the mail view's banner.
    func showNotice(_ text: String) {
        outboxNotice = MailController.Banner(text: text)
    }

    /// Before quitting: sends what waits for Undo Send right away, and saves the draft of
    /// every open compose window. Returns what could not be sent or saved.
    func prepareToQuit() async -> (sendFailures: [SendQueue.Failure], unsavedDrafts: [ComposeModel]) {
        let sendFailures = await sending.flush()
        var unsaved: [ComposeModel] = []
        for compose in openComposers.values where compose.isEditable && compose.needsSave {
            if !(await compose.saveDraft()) { unsaved.append(compose) }
        }
        return (sendFailures, unsaved)
    }

    /// The account a new message is sent from: the account of the folder open under
    /// Mailboxes, otherwise the first account.
    func defaultComposeAccountID() -> UUID? {
        if selection == .mailboxes, let id = mailboxFolderID, let folder = folder(withID: id),
           account(withID: folder.accountID) != nil {
            return folder.accountID
        }
        return accounts.first?.id
    }

    /// One folder stream per account; started and cancelled as accounts come and go.
    private func observeFolders() {
        let ids = Set(accounts.map(\.id))
        for (id, task) in folderObservers where !ids.contains(id) {
            task.cancel()
            folderObservers[id] = nil
            foldersByAccount[id] = nil
        }
        let library = library
        for id in ids where folderObservers[id] == nil {
            folderObservers[id] = Task { [weak self] in
                for await folders in library.folders(accountID: id) {
                    self?.foldersByAccount[id] = folders
                }
            }
        }
    }

    // MARK: Window

    func toggleSidebar() {
        isSidebarVisible.toggle()
    }
}
