# Macal

A native mail and calendar app for macOS 27.

![Macal](docs/screenshot.png)

[Download the latest release](https://github.com/TimAnthonyAlexander/macal/releases/latest), unzip it and move Macal to Applications.

## What it does

- Mail over IMAP and SMTP, with a local store, so lists open instantly and work offline
- Gmail, Microsoft and any other IMAP account; import from macOS Internet Accounts
- Notifications for new mail, with IDLE
- Instant search (⌥⌘F) with `from:`, `subject:`, `is:unread` and the like, plus search on the server
- Command palette (⌘K) for mail actions, folders, dates and commands
- Calendar with day, week and month views; drag, copy and paste events, edit them in place
- Invitations answered right from the message
- Insert your availability into a message
- Today: the day's agenda, mail from the people you're meeting, and open invitations

## Building

Open `Macal/Macal.xcodeproj` and run the `Macal` scheme. Everything that isn't UI lives in the
`MacalKit` package; `cd MacalKit && swift test` runs its tests.
