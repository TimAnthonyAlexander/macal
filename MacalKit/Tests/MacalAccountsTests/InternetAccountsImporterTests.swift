import Foundation
import GRDB
import MacalCore
import Testing
@testable import MacalAccounts

/// Builds a small database with the `Accounts4.sqlite` schema in a temporary directory.
private final class FixtureDatabase {
    let directory: URL
    let url: URL
    /// Kept open so recent writes stay in the `-wal` file, as with the live database.
    private(set) var pool: DatabasePool?

    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appending(path: "MacalImporterTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        url = directory.appending(path: "Accounts4.sqlite")
        let pool = try DatabasePool(path: url.path(percentEncoded: false))
        self.pool = pool
        try pool.write { db in
            try db.execute(
                sql: """
                    CREATE TABLE ZACCOUNTTYPE ( Z_PK INTEGER PRIMARY KEY, Z_ENT INTEGER, Z_OPT INTEGER, ZOBSOLETE INTEGER, ZSUPPORTSAUTHENTICATION INTEGER, ZSUPPORTSMULTIPLEACCOUNTS INTEGER, ZVISIBILITY INTEGER, ZACCOUNTTYPEDESCRIPTION VARCHAR, ZCREDENTIALPROTECTIONPOLICY VARCHAR, ZCREDENTIALTYPE VARCHAR, ZIDENTIFIER VARCHAR, ZOWNINGBUNDLEID VARCHAR );
                    CREATE TABLE ZACCOUNT ( Z_PK INTEGER PRIMARY KEY, Z_ENT INTEGER, Z_OPT INTEGER, ZACTIVE INTEGER, ZAUTHENTICATED INTEGER, ZSUPPORTSAUTHENTICATION INTEGER, ZVISIBLE INTEGER, ZWARMINGUP INTEGER, ZACCOUNTTYPE INTEGER, ZPARENTACCOUNT INTEGER, ZDATE TIMESTAMP, ZLASTCREDENTIALRENEWALREJECTIONDATE TIMESTAMP, ZACCOUNTDESCRIPTION VARCHAR, ZAUTHENTICATIONTYPE VARCHAR, ZCREDENTIALTYPE VARCHAR, ZIDENTIFIER VARCHAR, ZMODIFICATIONID VARCHAR, ZOWNINGBUNDLEID VARCHAR, ZUSERNAME VARCHAR, ZDATACLASSPROPERTIES BLOB );
                    CREATE TABLE ZACCOUNTPROPERTY ( Z_PK INTEGER PRIMARY KEY, Z_ENT INTEGER, Z_OPT INTEGER, ZOWNER INTEGER, ZKEY VARCHAR, ZVALUE BLOB );
                    INSERT INTO ZACCOUNTTYPE (Z_PK, ZIDENTIFIER) VALUES
                        (30, 'com.apple.account.IMAP'), (50, 'com.apple.account.SMTP'),
                        (24, 'com.apple.account.Google'), (16, 'com.apple.account.Exchange'),
                        (28, 'com.apple.account.AppleAccount'), (13, 'com.apple.account.CalDAV');
                    """)
        }
    }

    deinit {
        try? pool?.close()
        try? FileManager.default.removeItem(at: directory)
    }

    func addAccount(
        _ primaryKey: Int64, type: Int64, parent: Int64? = nil, description: String? = nil,
        username: String? = nil, identifier: String, authenticationType: String? = nil,
        properties: [String: Any] = [:]
    ) throws {
        try pool?.write { db in
            try db.execute(
                sql: """
                    INSERT INTO ZACCOUNT (Z_PK, ZACCOUNTTYPE, ZPARENTACCOUNT, ZACCOUNTDESCRIPTION,
                        ZUSERNAME, ZIDENTIFIER, ZAUTHENTICATIONTYPE, ZACTIVE, ZVISIBLE)
                    VALUES (?, ?, ?, ?, ?, ?, ?, 1, 1)
                    """,
                arguments: [primaryKey, type, parent, description, username, identifier, authenticationType])
            for (key, value) in properties {
                let data = try NSKeyedArchiver.archivedData(withRootObject: value, requiringSecureCoding: true)
                try db.execute(
                    sql: "INSERT INTO ZACCOUNTPROPERTY (ZOWNER, ZKEY, ZVALUE) VALUES (?, ?, ?)",
                    arguments: [primaryKey, key, data])
            }
        }
    }

    func fileContents() throws -> [Data] {
        try ["", "-wal"].map { try Data(contentsOf: URL(filePath: url.path(percentEncoded: false) + $0)) }
    }

    /// The shape of the real database: IMAP/SMTP pairs, parent rows under Google and iCloud,
    /// Google and Exchange accounts, and accounts that must be skipped.
    static func standard() throws -> FixtureDatabase {
        let fixture = try FixtureDatabase()
        // iCloud with its mail child rows: skipped.
        try fixture.addAccount(7, type: 28, description: "iCloud", username: "me@icloud.com", identifier: "ICLOUD")
        try fixture.addAccount(
            10, type: 50, parent: 7, identifier: "ICLOUD-SMTP", authenticationType: "parent",
            properties: ["PortNumber": NSNumber(value: 587), "SSLIsDirect": NSNumber(value: false)])
        try fixture.addAccount(
            11, type: 30, parent: 7, identifier: "ICLOUD-IMAP", authenticationType: "parent",
            properties: ["PortNumber": NSNumber(value: 993), "SendingAccountIdentifier": "ICLOUD-SMTP"])

        // IMAP 993 implicit TLS linked to SMTP 587 STARTTLS.
        try fixture.addAccount(
            19, type: 50, description: "Example SMTP", username: "tim@example.com", identifier: "SMTP-A",
            properties: [
                "Hostname": "smtp.example.com", "PortNumber": NSNumber(value: 587),
                "SSLEnabled": NSNumber(value: true), "SSLIsDirect": NSNumber(value: false),
            ])
        try fixture.addAccount(
            20, type: 30, description: "Tim @ Example", username: "tim-login", identifier: "IMAP-A",
            properties: [
                "Hostname": NSMutableString(string: "mail.example.com"), "PortNumber": NSNumber(value: 993),
                "SSLEnabled": NSNumber(value: true), "SSLIsDirect": NSNumber(value: true),
                "SendingAccountIdentifier": "SMTP-A", "IdentityEmailAddress": "tim@example.com",
                "EmailAliases": NSArray(array: [NSDictionary(dictionary: ["EmailAddress": "alias@example.com"])]),
                "ACPropertyFullName": "Tim",
            ])

        // IMAP 143 without SSLIsDirect linked to SMTP 465 without SSLIsDirect. Already imported.
        try fixture.addAccount(
            21, type: 50, identifier: "SMTP-B",
            properties: ["Hostname": "mail.other.org", "PortNumber": NSNumber(value: 465)])
        try fixture.addAccount(
            22, type: 30, description: "Other IMAP", username: "info@other.org", identifier: "IMAP-B",
            properties: [
                "Hostname": "mail.other.org", "PortNumber": NSNumber(value: 143),
                "SendingAccountIdentifier": "SMTP-B",
            ])

        // IMAP whose SMTP link points nowhere.
        try fixture.addAccount(
            23, type: 30, description: "Lonely IMAP", username: "lonely@example.net", identifier: "IMAP-C",
            properties: ["Hostname": "imap.example.net", "SendingAccountIdentifier": "MISSING"])

        // Google with its parent-type IMAP/SMTP rows.
        try fixture.addAccount(35, type: 24, description: "Work @ Gmail", username: "work@gmail.com", identifier: "GOOGLE-A")
        try fixture.addAccount(
            33, type: 30, parent: 35, identifier: "GOOGLE-A-IMAP", authenticationType: "parent",
            properties: ["Hostname": "imap.gmail.com", "SendingAccountIdentifier": "GOOGLE-A-SMTP"])
        try fixture.addAccount(
            36, type: 50, parent: 35, identifier: "GOOGLE-A-SMTP", authenticationType: "parent",
            properties: ["Hostname": "smtp.gmail.com"])
        // Google without an address: skipped.
        try fixture.addAccount(81, type: 24, description: "Google", identifier: "GOOGLE-EMPTY")

        // Exchange, Outlook.com consumer domain and a business domain.
        try fixture.addAccount(
            52, type: 16, description: "Home @ Outlook", username: "joe@outlook.de", identifier: "EXCHANGE-A",
            properties: ["IdentityEmailAddress": "joe@outlook.de", "EWSExternalURL": NSURL(string: "https://outlook.office365.com/EWS/Exchange.asmx")!])
        try fixture.addAccount(
            53, type: 16, description: "Company Exchange", username: "ceo@company.com", identifier: "EXCHANGE-B")

        // CalDAV: skipped.
        try fixture.addAccount(60, type: 13, description: "Calendar", username: "cal@example.com", identifier: "CALDAV")
        return fixture
    }
}

@Suite struct InternetAccountsImporterTests {
    @Test func mapsFixtureAccounts() throws {
        let fixture = try FixtureDatabase.standard()
        let existing = [
            MailAccount(
                displayName: "Other", emailAddress: "info@other.org", username: "info@other.org", auth: .password,
                imap: ServerEndpoint(host: "mail.other.org", port: 143, security: .startTLS),
                smtp: ServerEndpoint(host: "mail.other.org", port: 465, security: .tls),
                internetAccountsIdentifier: "IMAP-B")
        ]

        let candidates = try InternetAccountsImporter(databaseURL: fixture.url).candidates(existing: existing)

        #expect(candidates == [
            ImportCandidate(
                internetAccountsIdentifier: "EXCHANGE-B", displayName: "Company Exchange",
                emailAddress: "ceo@company.com", username: "ceo@company.com", auth: .microsoftOAuth,
                imap: ServerEndpoint(host: "outlook.office365.com", port: 993, security: .tls),
                smtp: ServerEndpoint(host: "smtp.office365.com", port: 587, security: .startTLS),
                alreadyImported: false),
            ImportCandidate(
                internetAccountsIdentifier: "EXCHANGE-A", displayName: "Home @ Outlook",
                emailAddress: "joe@outlook.de", username: "joe@outlook.de", auth: .microsoftOAuth,
                imap: ServerEndpoint(host: "outlook.office365.com", port: 993, security: .tls),
                smtp: ServerEndpoint(host: "smtp-mail.outlook.com", port: 587, security: .startTLS),
                alreadyImported: false),
            ImportCandidate(
                internetAccountsIdentifier: "IMAP-C", displayName: "Lonely IMAP",
                emailAddress: "lonely@example.net", username: "lonely@example.net", auth: .password,
                imap: ServerEndpoint(host: "imap.example.net", port: 993, security: .tls),
                smtp: nil,
                alreadyImported: false),
            ImportCandidate(
                internetAccountsIdentifier: "IMAP-B", displayName: "Other IMAP",
                emailAddress: "info@other.org", username: "info@other.org", auth: .password,
                imap: ServerEndpoint(host: "mail.other.org", port: 143, security: .startTLS),
                smtp: ServerEndpoint(host: "mail.other.org", port: 465, security: .tls),
                alreadyImported: true),
            ImportCandidate(
                internetAccountsIdentifier: "IMAP-A", displayName: "Tim @ Example",
                emailAddress: "tim@example.com", username: "tim-login", auth: .password,
                imap: ServerEndpoint(host: "mail.example.com", port: 993, security: .tls),
                smtp: ServerEndpoint(host: "smtp.example.com", port: 587, security: .startTLS),
                alreadyImported: false),
            ImportCandidate(
                internetAccountsIdentifier: "GOOGLE-A", displayName: "Work @ Gmail",
                emailAddress: "work@gmail.com", username: "work@gmail.com", auth: .password,
                imap: ServerEndpoint(host: "imap.gmail.com", port: 993, security: .tls),
                smtp: ServerEndpoint(host: "smtp.gmail.com", port: 465, security: .tls),
                alreadyImported: false),
        ])
    }

    @Test func senderNamesFromFullNameProperty() throws {
        let fixture = try FixtureDatabase.standard()
        try fixture.addAccount(
            90, type: 24, description: "Personal", username: "me@gmail.com", identifier: "GOOGLE-NAMED",
            properties: ["ACPropertyFullName": "  Tim Anthony Example "])
        try fixture.addAccount(
            91, type: 24, description: "Blank", username: "blank@gmail.com", identifier: "GOOGLE-BLANK",
            properties: ["ACPropertyFullName": "   "])
        let names = try InternetAccountsImporter(databaseURL: fixture.url).senderNames()
        #expect(names == ["IMAP-A": "Tim", "GOOGLE-NAMED": "Tim Anthony Example"])
    }

    @Test func leavesSourceDatabaseUntouched() throws {
        let fixture = try FixtureDatabase.standard()
        let before = try fixture.fileContents()
        let filesBefore = try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path(percentEncoded: false)).sorted()

        _ = try InternetAccountsImporter(databaseURL: fixture.url).candidates(existing: [])

        #expect(try fixture.fileContents() == before)
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path(percentEncoded: false)).sorted() == filesBefore)
    }

    @Test func missingDatabaseIsReported() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "missing-\(UUID().uuidString)/Accounts4.sqlite")
        #expect(throws: InternetAccountsImportError.databaseNotFound(path: url.path(percentEncoded: false))) {
            try InternetAccountsImporter(databaseURL: url).candidates(existing: [])
        }
    }

    @Test func deniedAccessMeansFullDiskAccess() throws {
        let fixture = try FixtureDatabase.standard()
        let path = fixture.url.path(percentEncoded: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path) }

        #expect(throws: InternetAccountsImportError.fullDiskAccessRequired) {
            try InternetAccountsImporter(databaseURL: fixture.url).candidates(existing: [])
        }
    }

    @Test func consumerDomains() {
        #expect(InternetAccountsImporter.isMicrosoftConsumerAddress("a@outlook.de"))
        #expect(InternetAccountsImporter.isMicrosoftConsumerAddress("a@Hotmail.co.uk"))
        #expect(InternetAccountsImporter.isMicrosoftConsumerAddress("a@live.com"))
        #expect(InternetAccountsImporter.isMicrosoftConsumerAddress("a@msn.com"))
        #expect(!InternetAccountsImporter.isMicrosoftConsumerAddress("a@company.com"))
        #expect(!InternetAccountsImporter.isMicrosoftConsumerAddress("a@liveevents.com"))
    }

    /// Reads the real `~/Library/Accounts/Accounts4.sqlite` (through a temporary copy).
    /// Prints only counts and hostnames.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MACAL_LIVE_TESTS"] == "1"))
    func liveDatabase() throws {
        let candidates = try InternetAccountsImporter().candidates(existing: [])
        let imap = candidates.filter { $0.auth == .password && $0.imap.host != "imap.gmail.com" }
        let google = candidates.filter { $0.imap.host == "imap.gmail.com" }
        let exchange = candidates.filter { $0.auth == .microsoftOAuth }
        print("Live import: \(candidates.count) candidates, \(imap.count) IMAP, \(google.count) Google, \(exchange.count) Exchange, \(imap.filter { $0.smtp != nil }.count) IMAP with SMTP")
        print("IMAP hosts: \(Set(imap.map { "\($0.imap.host):\($0.imap.port)/\($0.imap.security.rawValue)" }).sorted())")
        print("SMTP hosts: \(Set(imap.compactMap { $0.smtp.map { "\($0.host):\($0.port)/\($0.security.rawValue)" } }).sorted())")

        #expect(!imap.isEmpty)
        #expect(imap.allSatisfy { !$0.imap.host.isEmpty })
    }
}
