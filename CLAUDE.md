# Macal

Native macOS mail and calendar app (macOS 27, Swift 6.2+). SwiftUI app in `Macal/`,
all non-UI code in the `MacalKit` Swift package. See `README.md` for the target list.
Distributed as a Developer ID download, not through the Mac App Store, so the app is
not sandboxed.

## Build and test

- Package: `cd MacalKit && swift test`
- App: `xcodebuild -project Macal/Macal.xcodeproj -scheme Macal build`
- Live Gmail tests: `MACAL_LIVE_TESTS=1 MACAL_LIVE_GMAIL_USER=<address> swift test`.
  The app password comes from `MACAL_LIVE_GMAIL_PASSWORD_FILE` or the gitignored
  `credentials/live-gmail-app-password.txt`. They touch a real mailbox; run them only
  when asked. Never hard-code a real address in a test.
- The Xcode project uses synchronized folders: new files in `Macal/Macal/` need no
  project edits. Build settings (Info.plist keys, capabilities) live in `project.pbxproj`.

## Architecture

- The app imports only `MacalKit`, which re-exports every target.
- `MacalCore/Contracts.swift`, `ActionContracts.swift`, `LibraryContracts.swift` and
  `WriteContracts.swift` define the protocols between parts. Change a signature only
  together with every implementation, caller and test fake.
- One target per area, dependencies flowing toward `MacalCore`. `MacalIMAP` uses
  `MacalMIME` for previews; `MacalLibrary` wires everything together.
- IMAP capabilities that should not widen the public contract (draft search, UID-set
  fetches, previews) are `package` protocols in `MacalIMAP` (`IMAPDraftSession`,
  `IMAPUIDSetSession`, `IMAPPreviewSession`) that `MacalLibrary` casts to.
- Live stack wiring: `MacalLibrary/MacalEnvironment.swift` (`liveWithActions()`), used
  by `Macal/App/MailBackend.swift`. App-wide state: `Macal/App/AppModel.swift`.
- Store: GRDB `mail.sqlite` with `DatabaseMigrator` migrations (`v1`…); add a new
  migration, never edit a shipped one. Raw bodies are files in `bodies/`.
- Sync: newest ~200 messages per folder, older on demand (`loadOlder`). Unread mail
  below that window is fetched too (capped at 2,000 per folder) so unread counts match
  the lists. Previews come from partial `BODY.PEEK[section]<0.N>` fetches after the
  lists are stored.
- Sending: SMTP; Microsoft accounts fall back to Microsoft Graph `sendMail` when SMTP
  auth is refused. Gmail and Graph file sent mail themselves; others get an APPEND to Sent.
- Calendar is app-side only, on EventKit (`Macal/Calendar/CalendarStore.swift`).

## Rules

- IMAP reads use EXAMINE and `BODY.PEEK`. Reading never sets `\Seen` on its own;
  only explicit mail actions change flags. Writes go through `IMAPWriteSession` only.
- Never expunge without an explicit UID set (`UID EXPUNGE`); never a bare EXPUNGE.
- Live write tests act only inside folders they create (`Macal-Test-<UUID>`) and
  clean them up, even on failure. Tests never send real mail.
- Secrets go to the Keychain, never to `accounts.json`, the database or logs.
- `credentials/` is gitignored and holds real passwords. Never commit, print or copy it.
- Tests use the fake IMAP/SMTP servers and temporary stores. Never point a test at
  `~/Library/Application Support/Macal/` or the real Keychain.
- `~/Library/Accounts/Accounts4.sqlite` (Internet Accounts import) is read from a
  temporary copy, strictly read-only.
- Swift 6 strict concurrency in the package; public types are `Sendable`.
- American English in all UI strings, comments and identifiers.

## UI

- The sidebar owns the window: its material is the window background and the content
  is an inset rounded panel (`Shell/MainWindow.swift`, `ContentPanel`). Content that
  belongs in the toolbar band (list title, calendar controls) sits inside the panel,
  level with the window buttons, and must keep the panel's margins.
- Sidebar: Inbox, Sent, Junk (unified), Calendar, Mailboxes, gear for Settings.
  Shortcuts ⌘1–⌘5; calendar Day/Week/Month are ⌥⌘1–3.
- Clean macOS 26/27 look: system typography, SF Symbols, one accent, Liquid Glass only
  where macOS uses it. No decoration, no fake or placeholder data in the running app.
