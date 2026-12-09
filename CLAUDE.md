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
- Search: FTS5 table `messageSearch` (migration `v5`, `MailStore+Search.swift`), kept in
  step by triggers on `message` and by `storeRawBody`. Bodies of the cached window are
  downloaded in the background on unmetered networks (`BodyPrefetcher`) so they are
  searchable. "On Server" uses `UID SEARCH` / Gmail `X-GM-RAW` through the package
  protocol `IMAPSearchSession` (`ServerSearch.swift`); hits are cached. Query parsing is
  pure, in `MacalCore/Search.swift`.
- Invitations: parsing and REPLY building in `MacalMIME` (`ICalendar`, `Invitation`,
  `InvitationReply`, Windows time zones from `Resources/windowsZones.json`).
  `MacalLibrary/InvitationService` reads invitations, sends answers through the outbox
  and lists unanswered ones; `InvitationStore` keeps answers, seen versions and the
  calendar copies Macal created, as JSON in UserDefaults. EventKit cannot RSVP, so an
  answer is an iMIP REPLY plus a calendar copy matched by UID.
- Command palette: `Macal/Palette/`, ranking in `MacalPalette`. Menu and palette share
  `AppCommand` and `MailCommand`, so they cannot disagree.
- Availability: free slots and date detection in `MacalAvailability`, compose popover
  and settings in `Macal/Availability/`.
- Sending: SMTP; Microsoft accounts fall back to Microsoft Graph `sendMail` when SMTP
  auth is refused. Gmail and Graph file sent mail themselves; others get an APPEND to Sent.
- Calendar is app-side only, on EventKit (`Macal/Calendar/CalendarStore.swift`).
- Account export/import (Settings › Accounts): file format and import rules in
  `MacalAccounts/AccountTransfer.swift`, sheets in `Macal/Accounts/AccountTransferViews.swift`,
  UTI `de.timanthonyalexander.macal.accounts` in `Macal/Macal-Info.plist` (`INFOPLIST_FILE`).
  A `.macalaccounts` file is a JSON envelope `{format: "macal-accounts", version: 1, kdf:
  {PBKDF2-SHA256, iterations ≥ 600000, salt}, sealed}`; `sealed` is AES-GCM over the accounts,
  their credentials and Graph send transport. Import adds without a server check.

## Rules

- IMAP reads use EXAMINE and `BODY.PEEK`. Reading never sets `\Seen` on its own;
  only explicit mail actions change flags. Writes go through `IMAPWriteSession` only.
- Never expunge without an explicit UID set (`UID EXPUNGE`); never a bare EXPUNGE.
- Live write tests act only inside folders they create (`Macal-Test-<UUID>`) and
  clean them up, even on failure. Tests never send real mail.
- Secrets go to the Keychain, never to `accounts.json`, the database or logs. The only
  exception is an account export file, encrypted, and only ever written where the user
  chooses in the save panel.
- `credentials/` is gitignored and holds real passwords. Never commit, print or copy it.
- Tests use the fake IMAP/SMTP servers and temporary stores. Never point a test at
  `~/Library/Application Support/Macal/`. The only tests that touch the real Keychain
  are `KeychainCredentialStoreTests`, under a random service name, cleaned up after.
- Tests never touch EventKit, Contacts or anything that shows a permission prompt or a
  window; that logic lives in pure types tested with plain values.
- `~/Library/Accounts/Accounts4.sqlite` (Internet Accounts import) is read from a
  temporary copy, strictly read-only.
- Swift 6 strict concurrency in the package; public types are `Sendable`.
- American English in all UI strings, comments and identifiers.

## UI

- The sidebar owns the window: its material is the window background and the content
  is an inset rounded panel (`Shell/MainWindow.swift`, `ContentPanel`). Content that
  belongs in the toolbar band (list title, calendar controls) sits inside the panel,
  level with the window buttons, and must keep the panel's margins.
- Sidebar: Today, Inbox, Sent, Junk (unified), Calendar, Mailboxes, gear for Settings.
  Shortcuts ⌘1–⌘6; calendar Day/Week/Month are ⌥⌘1–3. Inbox stays the default selection.
- Today (`Today/TodayView.swift`): the agenda, mail from today's people and unanswered
  invitations. Its rules live in `MacalToday`.
- Calendar clicks: a single click on an event selects it (neutral outline, nothing opens);
  a double click opens it; clicking empty space deselects and remembers that day/time for
  Paste; a double click there creates an event. Each target has one `onTapGesture` that
  reads `NSApp.currentEvent?.clickCount` (`Click.isDouble`); never `onTapGesture(count: 2)`,
  which delays every single click until the double-click interval passes. Open and create
  go through `CalendarActions.open`/`create` in `CalendarRootView`. One event-view popover
  per grid region, anchored to the opened event's rect, never one per event.
- Event view (`Calendar/EventView.swift`): the only view for reading and editing an event,
  a ~340 pt popover; there is no editor sheet. Fields save on their own through
  `CalendarStore.update`, which writes only the fields that changed. Changes to a repeating
  event wait for "This Event Only / All Future Events", asked in place; Esc takes them back.
  Read-only calendars and invitations organized by someone else show values as text.
  Creating (double click, ⌘N, palette, a date in a message) writes "New Event" right away
  and opens it with the title selected. Errors show in place, never as alerts. Repeat
  rules, alerts, timing edits and the change/span rules are pure in `MacalCalendar`.
- Calendar keys while the grid has focus: Return opens, ⌫ deletes (asks about repeating
  events), Esc deselects, ⌘D duplicates (Edit menu item via the `calendarCommands` focused
  value), ⌘X/⌘C/⌘V cut, copy and paste events. Cut/Copy/Paste/Delete are the Edit menu's
  own items through `onCutCommand` etc., so text fields keep them. Placement, the event
  clipboard and the copied plain text are pure types in `MacalCalendar`.
- Dragging events: any piece of a timed event, an all-day bar or a month line moves the
  whole event (`CalendarActions.drop`); ⌥ copies through `createCopy` (copy cursor, never
  asks about the series). Timed events dragged into the all-day row become all-day on that
  day; all-day events dragged into the hour grid become one hour at the drop time. Week/day
  draw the event where it lands (the original stays faint); month highlights the target
  day. Read-only events (`CalendarEvent.isReadOnly`: read-only calendar or someone else's
  invitation) only ⌥-copy, into the default calendar. Esc cancels (`EventDragKeys`, a local
  key monitor). Repeating events ask with the `confirmationDialog` on drop. The drop
  timing (`EventMove`) is pure in `MacalCalendar`; the grids only map pointer positions.
- Calendar scrolling: the grids sit on an unbounded `CalendarStrip` (`MacalCalendar`; day and
  week indices from a fixed origin). `CalendarRootView.position` is the leftmost column's
  strip day (day/week) or the top row's strip week (month), fractional while scrolling.
  Week/day swipe sideways by days under a fixed hour gutter; month scrolls by week rows,
  six in view. Both snap to whole units when the gesture ends (`StripScrollTracker`, fed
  by `StripScroller`/`ScrollWheelReader`, a local scroll-wheel monitor; vertical gestures
  over the hour grid pass through, nothing scrolls while a mouse button is down). The grid
  views are `Animatable` on the position, so Previous/Today/Next and palette dates animate
  by redrawing the days in view each frame; long jumps animate only their last part.
  Events load for a window around the view (`CalendarLoadWindow`) into `CalendarSnapshot`,
  which hands each grid the days it shows; piece IDs carry the day, so they survive
  scrolling. Week title: the seven days in view; month title and dimming: the month filling
  most of the view (`focusMonth`). Scrolling closes the open event view; a created event
  off-screen is scrolled into view (`TimeReveal` for the hours).
- Shortcuts: ⌘K command palette, ⌥⌘F search the mail list, ⌥⌘A Insert Availability in
  compose. ⌘K in compose stays Add Link.
- Background activity (sync, older messages) shows only as a small faded spinner at the
  bottom of the sidebar, never inside lists.
- Clean macOS 26/27 look: system typography, SF Symbols, one accent, Liquid Glass only
  where macOS uses it. No decoration, no fake or placeholder data in the running app.
- Design language: cleanism (`~/.claude/skills/cleanism/`), applied natively: accent only
  on the one primary action, focus and real alerts; hierarchy through type; no cards or
  boxes in boxes; quiet controls; rows that save on their own; confirm in place; empty
  states are one sentence plus the way forward. Also `~/lycea/docs/VIBECODING.md` and
  `HUMANWRITING.md`; cleanism wins on conflicts.
