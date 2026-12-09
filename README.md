# Macal

A native Swift mail and calendar app for macOS.

- Mail over IMAP and SMTP, with a local store for offline reading and fast lists
- Microsoft accounts through OAuth, sending through Microsoft Graph
- Account import from macOS Internet Accounts
- Export and import accounts with their passwords and sign-ins to move Macal to another
  Mac, in a passphrase-encrypted `.macalaccounts` file
- Compose with rich text, address suggestions and Undo Send
- Instant search (⌥⌘F) over a local full-text index, with `from:`, `to:`, `subject:`,
  `has:attachment`, `is:unread`, `is:flagged`, `before:`, `after:`, and an "On Server"
  section for mail outside the local cache
- Command palette (⌘K): mail actions, folders, calendar views and dates, app commands,
  and message hits
- Calendar on EventKit: day/week time grid that swipes sideways by days, month grid that
  scrolls by weeks, both snapping into place and unbounded, list; click to select,
  double-click to open, Return, ⌫, Esc, ⌘D duplicate and ⌘X/⌘C/⌘V for events; drag events
  to another time or day (in and out of the all-day row), ⌥-drag to copy. One event
  view reads and edits everything in place (time, repeat, alerts, calendar, location, URL,
  notes, invitees and their answers), saving as you go
- Invitations in mail: details, updates and cancellations, answered by mail (iMIP) and added to the chosen calendar
- Insert Availability in compose, and dates in messages that open a new event, using the times you offered
- Today: the day's agenda, recent mail from the people you're meeting, and invitations you haven't answered

## Requirements

- macOS 27
- Xcode with Swift 6.2

## Layout

| Path | What it is |
|---|---|
| `Macal/` | The SwiftUI app (Xcode project) |
| `MacalKit/` | Swift package with everything that is not UI |
| `design/` | App icon options; `onboarding.md`, the planned first-run flow |

`MacalKit` targets:

| Target | Purpose |
|---|---|
| `MacalCore` | Shared models and the protocols between parts |
| `MacalMIME` | RFC 5322 / MIME parsing, message building, reply and forward, iCalendar invitations and replies |
| `MacalIMAP` | IMAP client on swift-nio-imap |
| `MacalSMTP` | SMTP client, implicit TLS and STARTTLS |
| `MacalAuth` | Keychain credentials, Microsoft OAuth, Graph sending |
| `MacalAccounts` | Account repository, Internet Accounts import, the encrypted account export file |
| `MacalLibrary` | GRDB mail store, sync engine, mail actions, outbox, invitation answers |
| `MacalPalette` | Command palette fuzzy matching, recent-use ranking, date queries |
| `MacalAvailability` | Free slots from busy time, availability lines, dates detected in message text |
| `MacalToday` | The Today view's rules: agenda order, the next event, people of today's events matched to mail |
| `MacalCalendar` | Where duplicated, pasted and dragged events go, the event clipboard, an event's plain-text form, repeat rules, alerts, which edited fields to save, and the scrolling day/week strip (snapping, titles, load windows) |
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
