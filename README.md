# Macal

A native Swift mail and calendar app for macOS.

- Mail over IMAP and SMTP, with a local store for offline reading and fast lists
- Microsoft accounts through OAuth, sending through Microsoft Graph
- Account import from macOS Internet Accounts
- Compose with rich text, address suggestions and Undo Send
- Calendar on EventKit: day/week time grid, month grid, list, event editor

## Requirements

- macOS 27
- Xcode with Swift 6.2

## Layout

| Path | What it is |
|---|---|
| `Macal/` | The SwiftUI app (Xcode project) |
| `MacalKit/` | Swift package with everything that is not UI |
| `design/` | App icon options |

`MacalKit` targets:

| Target | Purpose |
|---|---|
| `MacalCore` | Shared models and the protocols between parts |
| `MacalMIME` | RFC 5322 / MIME parsing, message building, reply and forward |
| `MacalIMAP` | IMAP client on swift-nio-imap |
| `MacalSMTP` | SMTP client, implicit TLS and STARTTLS |
| `MacalAuth` | Keychain credentials, Microsoft OAuth, Graph sending |
| `MacalAccounts` | Account repository, Internet Accounts import |
| `MacalLibrary` | GRDB mail store, sync engine, mail actions, outbox |
| `MacalKit` | Umbrella that re-exports all of the above |

## Build and run

Open `Macal/Macal.xcodeproj` and run the `Macal` scheme. The project references
`MacalKit` as a local package.

## Tests

```sh
cd MacalKit
swift test
```

Live tests against a real Gmail account are off by default:

```sh
MACAL_LIVE_TESTS=1 \
MACAL_LIVE_GMAIL_USER=you@gmail.com \
swift test
```

The app password is read from `MACAL_LIVE_GMAIL_PASSWORD_FILE`, or from
`credentials/live-gmail-app-password.txt` at the repository root (gitignored).

## Data

- Accounts, mail database and bodies: `~/Library/Application Support/Macal/`
  (`accounts.json`, `mail.sqlite`, `bodies/`)
- Passwords and tokens: the Keychain
