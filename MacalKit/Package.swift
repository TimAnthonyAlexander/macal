// swift-tools-version: 6.2

import PackageDescription

// One target per area so parallel work on one area never breaks another area's build.
// The app imports only `MacalKit`, which re-exports everything.
let package = Package(
    name: "MacalKit",
    platforms: [
        .macOS("27.0"),
    ],
    products: [
        .library(name: "MacalKit", targets: ["MacalKit"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-nio-imap", from: "0.5.0"),
        .package(url: "https://github.com/apple/swift-nio", from: "2.64.0"),
        .package(url: "https://github.com/apple/swift-nio-ssl", from: "2.24.0"),
        .package(url: "https://github.com/groue/GRDB.swift", from: "7.9.0"),
    ],
    targets: [
        // Shared models, contracts and header decoding. No dependencies.
        .target(name: "MacalCore"),

        // RFC 5322 / MIME parsing into `MessageContent`.
        .target(name: "MacalMIME", dependencies: ["MacalCore"]),

        // IMAP client on swift-nio-imap. MacalMIME decodes partially fetched parts into previews.
        .target(
            name: "MacalIMAP",
            dependencies: [
                "MacalCore", "MacalMIME",
                .product(name: "NIOIMAP", package: "swift-nio-imap"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOSSL", package: "swift-nio-ssl"),
            ]
        ),

        // SMTP client on swift-nio + NIOSSL (implicit TLS and STARTTLS).
        .target(
            name: "MacalSMTP",
            dependencies: [
                "MacalCore",
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOSSL", package: "swift-nio-ssl"),
            ]
        ),

        // Keychain credential store, Microsoft OAuth, credential provider.
        .target(name: "MacalAuth", dependencies: ["MacalCore"]),

        // Account repository and macOS Internet Accounts import.
        .target(
            name: "MacalAccounts",
            dependencies: [
                "MacalCore",
                .product(name: "GRDB", package: "GRDB.swift"),
            ]
        ),

        // Local mail store (GRDB) and sync engine: implements MailLibrary and MailSyncEngine.
        .target(
            name: "MacalLibrary",
            dependencies: [
                "MacalCore", "MacalMIME", "MacalIMAP", "MacalSMTP", "MacalAuth", "MacalAccounts",
                .product(name: "GRDB", package: "GRDB.swift"),
            ]
        ),

        // Umbrella re-exporting every area for the app.
        .target(
            name: "MacalKit",
            dependencies: [
                "MacalCore", "MacalMIME", "MacalIMAP", "MacalSMTP", "MacalAuth", "MacalAccounts",
                "MacalLibrary",
            ]
        ),

        .testTarget(name: "MacalCoreTests", dependencies: ["MacalCore"]),
        .testTarget(name: "MacalMIMETests", dependencies: ["MacalMIME"]),
        .testTarget(name: "MacalIMAPTests", dependencies: ["MacalIMAP"]),
        .testTarget(name: "MacalSMTPTests", dependencies: ["MacalSMTP"]),
        .testTarget(name: "MacalAuthTests", dependencies: ["MacalAuth"]),
        .testTarget(name: "MacalAccountsTests", dependencies: ["MacalAccounts"]),
        .testTarget(name: "MacalLibraryTests", dependencies: ["MacalLibrary"]),
    ]
)
