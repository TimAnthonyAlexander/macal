import Foundation
import GRDB
import MacalCore

public enum InternetAccountsImportError: Error, Equatable, Sendable {
    /// macOS refused to open the database: Macal lacks Full Disk Access.
    case fullDiskAccessRequired
    /// There is no Internet Accounts database at the expected path.
    case databaseNotFound(path: String)
    /// The database exists and is readable but could not be copied or queried.
    case unreadableDatabase(reason: String)

    /// Opens System Settings > Privacy & Security > Full Disk Access.
    public static let fullDiskAccessSettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!
}

/// Reads mail account settings from macOS Internet Accounts (`Accounts4.sqlite`).
///
/// The database belongs to macOS. It is never opened in place: the database and its
/// `-wal`/`-shm` files are copied to a private temporary directory, the copy is opened
/// read-only, and the copy is removed afterwards.
public struct InternetAccountsImporter: Sendable {
    public static let defaultDatabaseURL = URL.libraryDirectory
        .appending(path: "Accounts/Accounts4.sqlite", directoryHint: .notDirectory)

    public let databaseURL: URL

    public init(databaseURL: URL = InternetAccountsImporter.defaultDatabaseURL) {
        self.databaseURL = databaseURL
    }

    /// Every importable mail account, sorted by display name.
    /// Throws `InternetAccountsImportError.fullDiskAccessRequired` when access is denied.
    public func candidates(existing: [MailAccount]) throws -> [ImportCandidate] {
        let accounts = try withDatabaseCopy { try AccountRow.fetchMailAccounts(in: $0) }
        let importedIdentifiers = Set(existing.compactMap(\.internetAccountsIdentifier))
        let accountsByIdentifier = Dictionary(
            accounts.compactMap { row in row.identifier.map { ($0, row) } },
            uniquingKeysWith: { first, _ in first })

        var candidates: [ImportCandidate] = []
        for account in accounts {
            guard var candidate = Self.candidate(for: account, accountsByIdentifier: accountsByIdentifier)
            else { continue }
            candidate.alreadyImported = importedIdentifiers.contains(candidate.internetAccountsIdentifier)
            candidates.append(candidate)
        }
        // A Google account added with a non-Gmail address (e.g. for Safari or Calendar sign-in)
        // has no Gmail mailbox when that address's mail lives elsewhere. If an IMAP account
        // for the same address exists, it is the real mailbox: drop the Google candidate.
        let imapAddresses = Set(
            candidates
                .filter { $0.auth == .password && $0.imap.host.lowercased() != Self.gmailIMAPHost }
                .map { $0.emailAddress.lowercased() }
        )
        candidates.removeAll { candidate in
            candidate.imap.host.lowercased() == Self.gmailIMAPHost
                && imapAddresses.contains(candidate.emailAddress.lowercased())
        }
        return candidates.sorted { lhs, rhs in
            switch lhs.displayName.localizedStandardCompare(rhs.displayName) {
            case .orderedAscending: true
            case .orderedDescending: false
            case .orderedSame: lhs.internetAccountsIdentifier < rhs.internetAccountsIdentifier
            }
        }
    }

    /// The sender name ("Full Name") of each Internet Accounts entry that has one, keyed by
    /// `ImportCandidate.internetAccountsIdentifier`. Separate from `candidates` because
    /// `ImportCandidate` has no field for it; use it to fill `MailAccount.senderName` on import.
    public func senderNames() throws -> [String: String] {
        let accounts = try withDatabaseCopy { try AccountRow.fetchMailAccounts(in: $0) }
        var names: [String: String] = [:]
        for account in accounts {
            guard let identifier = account.identifier, let name = account.string(.fullName) else { continue }
            names[identifier] = name
        }
        return names
    }

    // MARK: - Mapping

    static func candidate(
        for account: AccountRow, accountsByIdentifier: [String: AccountRow]
    ) -> ImportCandidate? {
        guard let identifier = account.identifier else { return nil }
        switch account.type {
        case AccountRow.imapType:
            return imapCandidate(for: account, identifier: identifier, accountsByIdentifier: accountsByIdentifier)
        case AccountRow.googleType:
            return googleCandidate(for: account, identifier: identifier)
        case AccountRow.exchangeType:
            return exchangeCandidate(for: account, identifier: identifier)
        default:
            return nil
        }
    }

    /// A visible, top-level IMAP account. IMAP rows that belong to another account
    /// (Google, iCloud) carry `ZPARENTACCOUNT` and `ZAUTHENTICATIONTYPE = "parent"`.
    private static func imapCandidate(
        for account: AccountRow, identifier: String, accountsByIdentifier: [String: AccountRow]
    ) -> ImportCandidate? {
        guard account.parent == nil, account.authenticationType != "parent",
            let host = account.string(.hostname)
        else { return nil }

        let imapSecurity: ConnectionSecurity =
            switch (account.bool(.sslIsDirect), account.int(.portNumber)) {
            case (true?, _): .tls
            case (false?, _): .startTLS
            case (nil, nil), (nil, 993?): .tls
            case (nil, _?): .startTLS
            }
        let imap = ServerEndpoint(
            host: host,
            port: account.int(.portNumber) ?? (imapSecurity == .tls ? 993 : 143),
            security: imapSecurity)

        // The IMAP account names its SMTP account by `ZACCOUNT.ZIDENTIFIER`.
        var smtp: ServerEndpoint?
        if let sendingIdentifier = account.string(.sendingAccountIdentifier),
            let sending = accountsByIdentifier[sendingIdentifier],
            sending.type == AccountRow.smtpType,
            let smtpHost = sending.string(.hostname)
        {
            let smtpSecurity: ConnectionSecurity =
                switch (sending.bool(.sslIsDirect), sending.int(.portNumber)) {
                case (true?, _): .tls
                case (false?, _): .startTLS
                case (nil, nil), (nil, 465?): .tls
                case (nil, _?): .startTLS
                }
            smtp = ServerEndpoint(
                host: smtpHost,
                port: sending.int(.portNumber) ?? (smtpSecurity == .tls ? 465 : 587),
                security: smtpSecurity)
        }

        let username = account.username ?? ""
        let email = account.string(.identityEmailAddress) ?? username
        return ImportCandidate(
            internetAccountsIdentifier: identifier,
            displayName: account.accountDescription ?? email,
            emailAddress: email,
            username: username.isEmpty ? email : username,
            auth: .password,
            imap: imap,
            smtp: smtp,
            alreadyImported: false)
    }

    static let gmailIMAPHost = "imap.gmail.com"

    /// Gmail with an app password.
    private static func googleCandidate(for account: AccountRow, identifier: String) -> ImportCandidate? {
        guard let email = account.username ?? account.string(.identityEmailAddress) else { return nil }
        return ImportCandidate(
            internetAccountsIdentifier: identifier,
            displayName: account.accountDescription ?? email,
            emailAddress: email,
            username: email,
            auth: .password,
            imap: ServerEndpoint(host: "imap.gmail.com", port: 993, security: .tls),
            smtp: ServerEndpoint(host: "smtp.gmail.com", port: 465, security: .tls),
            alreadyImported: false)
    }

    /// Microsoft 365 or Outlook.com over IMAP/SMTP with OAuth.
    private static func exchangeCandidate(for account: AccountRow, identifier: String) -> ImportCandidate? {
        guard let email = account.string(.identityEmailAddress) ?? account.username else { return nil }
        let smtpHost = isMicrosoftConsumerAddress(email) ? "smtp-mail.outlook.com" : "smtp.office365.com"
        return ImportCandidate(
            internetAccountsIdentifier: identifier,
            displayName: account.accountDescription ?? email,
            emailAddress: email,
            username: account.username ?? email,
            auth: .microsoftOAuth,
            imap: ServerEndpoint(host: "outlook.office365.com", port: 993, security: .tls),
            smtp: ServerEndpoint(host: smtpHost, port: 587, security: .startTLS),
            alreadyImported: false)
    }

    /// outlook.*, hotmail.*, live.* and msn.com are Microsoft consumer (Outlook.com) domains.
    static func isMicrosoftConsumerAddress(_ email: String) -> Bool {
        guard let at = email.lastIndex(of: "@") else { return false }
        let domain = email[email.index(after: at)...].lowercased()
        return domain == "msn.com"
            || ["outlook.", "hotmail.", "live."].contains { domain.hasPrefix($0) }
    }

    // MARK: - Database access

    /// Copies the database with its WAL files into a fresh temporary directory, opens the
    /// copy read-only, and removes the copy when `body` returns.
    private func withDatabaseCopy<T>(_ body: (Database) throws -> T) throws -> T {
        try checkReadable(databaseURL)

        let fileManager = FileManager.default
        let copyDirectory = fileManager.temporaryDirectory
            .appending(path: "MacalAccountsImport-\(UUID().uuidString)", directoryHint: .isDirectory)
        try fileManager.createDirectory(at: copyDirectory, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: copyDirectory) }

        let copyURL = copyDirectory.appending(path: databaseURL.lastPathComponent, directoryHint: .notDirectory)
        for suffix in ["", "-wal", "-shm"] {
            let source = URL(filePath: databaseURL.path(percentEncoded: false) + suffix)
            let destination = URL(filePath: copyURL.path(percentEncoded: false) + suffix)
            do {
                try fileManager.copyItem(at: source, to: destination)
            } catch let error as CocoaError {
                if suffix.isEmpty || error.code != .fileReadNoSuchFile {
                    throw Self.importError(for: error)
                }
            }
        }

        do {
            var configuration = Configuration()
            configuration.readonly = true
            configuration.label = "InternetAccountsImport"
            let queue = try DatabaseQueue(path: copyURL.path(percentEncoded: false), configuration: configuration)
            defer { try? queue.close() }
            return try queue.read(body)
        } catch let error as DatabaseError {
            throw InternetAccountsImportError.unreadableDatabase(reason: error.description)
        }
    }

    /// Tells a missing database apart from one that the privacy system (TCC) blocks.
    private func checkReadable(_ url: URL) throws {
        let descriptor = open(url.path(percentEncoded: false), O_RDONLY)
        guard descriptor < 0 else {
            close(descriptor)
            return
        }
        switch errno {
        case ENOENT, ENOTDIR:
            throw InternetAccountsImportError.databaseNotFound(path: url.path(percentEncoded: false))
        case EPERM, EACCES:
            throw InternetAccountsImportError.fullDiskAccessRequired
        case let code:
            throw InternetAccountsImportError.unreadableDatabase(reason: String(cString: strerror(code)))
        }
    }

    private static func importError(for error: CocoaError) -> InternetAccountsImportError {
        if let posix = error.underlying as? POSIXError, posix.code == .EPERM || posix.code == .EACCES {
            return .fullDiskAccessRequired
        }
        if error.code == .fileReadNoPermission {
            return .fullDiskAccessRequired
        }
        return .unreadableDatabase(reason: error.localizedDescription)
    }
}

// MARK: - Rows

/// One `ZACCOUNT` row of a mail-related type, with its decoded properties.
struct AccountRow {
    static let imapType = "com.apple.account.IMAP"
    static let smtpType = "com.apple.account.SMTP"
    static let googleType = "com.apple.account.Google"
    static let exchangeType = "com.apple.account.Exchange"

    enum PropertyKey: String, CaseIterable {
        case hostname = "Hostname"
        case portNumber = "PortNumber"
        case sslEnabled = "SSLEnabled"
        case sslIsDirect = "SSLIsDirect"
        case identityEmailAddress = "IdentityEmailAddress"
        case sendingAccountIdentifier = "SendingAccountIdentifier"
        /// The sender name Mail uses ("Full Name" in Mail's account settings). Seen on IMAP,
        /// Google and Exchange accounts.
        case fullName = "ACPropertyFullName"
    }

    var primaryKey: Int64
    var parent: Int64?
    var type: String
    var accountDescription: String?
    var username: String?
    var identifier: String?
    var authenticationType: String?
    var properties: [PropertyKey: Any] = [:]

    func string(_ key: PropertyKey) -> String? {
        let value: Any? =
            if let array = properties[key] as? [Any] { array.first } else { properties[key] }
        guard let string = value as? String else { return nil }
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    func int(_ key: PropertyKey) -> Int? {
        switch properties[key] {
        case let number as NSNumber: number.intValue
        case let string as String: Int(string.trimmingCharacters(in: .whitespaces))
        default: nil
        }
    }

    func bool(_ key: PropertyKey) -> Bool? {
        switch properties[key] {
        case let number as NSNumber: number.boolValue
        case let string as String: ["1", "yes", "true"].contains(string.lowercased())
        default: nil
        }
    }

    static func fetchMailAccounts(in db: Database) throws -> [AccountRow] {
        let types = [imapType, smtpType, googleType, exchangeType]
        let accountRows = try Row.fetchAll(
            db,
            sql: """
                SELECT a.Z_PK, a.ZPARENTACCOUNT, a.ZACCOUNTDESCRIPTION, a.ZUSERNAME,
                       a.ZIDENTIFIER, a.ZAUTHENTICATIONTYPE, t.ZIDENTIFIER AS TYPE
                FROM ZACCOUNT a JOIN ZACCOUNTTYPE t ON t.Z_PK = a.ZACCOUNTTYPE
                WHERE t.ZIDENTIFIER IN (?, ?, ?, ?)
                ORDER BY a.Z_PK
                """,
            arguments: StatementArguments(types))

        var accounts: [Int64: AccountRow] = [:]
        var order: [Int64] = []
        for row in accountRows {
            let primaryKey: Int64 = row["Z_PK"]
            accounts[primaryKey] = AccountRow(
                primaryKey: primaryKey,
                parent: row["ZPARENTACCOUNT"],
                type: row["TYPE"],
                accountDescription: nonEmpty(row["ZACCOUNTDESCRIPTION"]),
                username: nonEmpty(row["ZUSERNAME"]),
                identifier: nonEmpty(row["ZIDENTIFIER"]),
                authenticationType: nonEmpty(row["ZAUTHENTICATIONTYPE"]))
            order.append(primaryKey)
        }

        let keys = PropertyKey.allCases.map(\.rawValue)
        let placeholders = Array(repeating: "?", count: keys.count).joined(separator: ", ")
        let propertyRows = try Row.fetchCursor(
            db,
            sql: "SELECT ZOWNER, ZKEY, ZVALUE FROM ZACCOUNTPROPERTY WHERE ZKEY IN (\(placeholders))",
            arguments: StatementArguments(keys))
        while let row = try propertyRows.next() {
            guard let owner: Int64 = row["ZOWNER"], accounts[owner] != nil,
                let keyName: String = row["ZKEY"], let key = PropertyKey(rawValue: keyName),
                let data: Data = row["ZVALUE"], let value = decodeArchivedValue(data)
            else { continue }
            accounts[owner]?.properties[key] = value
        }

        return order.compactMap { accounts[$0] }
    }

    /// Property values are NSKeyedArchiver archives of plist-like objects.
    static func decodeArchivedValue(_ data: Data) -> Any? {
        let allowedClasses: [AnyClass] = [
            NSString.self, NSNumber.self, NSURL.self, NSArray.self, NSDictionary.self, NSData.self, NSDate.self,
        ]
        return try? NSKeyedUnarchiver.unarchivedObject(ofClasses: allowedClasses, from: data)
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty
        else { return nil }
        return trimmed
    }
}
