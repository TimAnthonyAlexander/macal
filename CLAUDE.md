# Macal

Native macOS mail and calendar app. SwiftUI app in `Macal/`, all non-UI code in
the `MacalKit` Swift package. See `README.md` for the target list.

## Build and test

- Package: `cd MacalKit && swift test`
- App: `xcodebuild -project Macal/Macal.xcodeproj -scheme Macal build`
- Live Gmail tests need `MACAL_LIVE_TESTS=1` and `MACAL_LIVE_GMAIL_USER`. They
  touch a real mailbox; do not run them unless asked.

## Architecture

- The app imports only `MacalKit`, which re-exports every target.
- `MacalCore/Contracts.swift`, `ActionContracts.swift`, `LibraryContracts.swift`
  and `WriteContracts.swift` define the protocols between parts. Change a
  signature only together with every implementation and caller.
- One target per area. Keep dependencies flowing toward `MacalCore`; only
  `MacalLibrary` depends on the protocol implementations.
- Wiring of the live stack: `MacalLibrary/MacalEnvironment.swift`, used by
  `Macal/App/MailBackend.swift`. App-wide state: `Macal/App/AppModel.swift`.
- Calendar is app-side only, on EventKit (`Macal/Calendar/CalendarStore.swift`).

## Rules

- IMAP reads use EXAMINE and `BODY.PEEK[]`. Reading must never set `\Seen` on
  its own; only explicit mail actions change flags.
- Secrets go to the Keychain, never to `accounts.json` or the database.
- `credentials/` is gitignored and holds real passwords. Never commit, print or
  copy its contents.
- Tests use the fake IMAP/SMTP servers and temporary stores. Never point a test
  at `~/Library/Application Support/Macal/`.
- Swift 6.2 strict concurrency in the package; public types are `Sendable`.
- American English in all UI strings, comments and identifiers.
