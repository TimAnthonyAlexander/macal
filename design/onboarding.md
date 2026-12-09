# Onboarding

Planned, not built. Comes after search, the command palette, invitations,
availability and Today.

## Today

- Launch opens the main window on an empty Inbox with "No Mail Accounts" and an
  "Add Account…" button (`Mail/MailView.swift`). The sidebar shows every item, all empty.
- The button opens the Settings window, then the add-account sheet over it.
- The chooser lists Import from This Mac, Microsoft, Gmail and Other IMAP as text rows.
- Other IMAP asks for host, port and security for IMAP and SMTP. There is no
  autodiscovery.
- Calendar access is asked when the Calendar tab opens, Contacts access on the first
  address suggestion in compose. Neither is explained beforehand.

## The window

- A separate window, shown at launch instead of the main window whenever there are no
  accounts. About 480 × 540 pt, centered, not resizable, title bar hidden, traffic
  lights kept, movable by its background.
- Implemented as the content of the `main` Window scene, so the last step can turn the
  same window into the main window. Closing it quits.
- Every step uses one frame: the app icon or one SF Symbol at the top, a `.largeTitle`
  bold headline, one line of secondary text, the step's controls, one
  `.borderedProminent` large button at the bottom right, Back as a plain button at the
  bottom left.
- System font, accent color, window material. No illustrations, no page dots.
- Follows cleanism (`~/.claude/skills/cleanism/`): the accent only on the one primary
  button and focus, hierarchy through type with two weights, quiet borderless fields,
  errors in place under the field, short plain copy. The small window is Tim's explicit
  choice and overrides cleanism's "no small modals" for this flow only.

## Motion

- Launch: the app icon drops in with a spring and slight overshoot; the headline, line
  and field fade up about 60 ms apart.
- Between steps: content pushes left (forward) or right (Back). The window height
  animates to each step's height. The top symbol morphs with
  `contentTransition(.symbolEffect(.replace))`.
- Verifying: the primary button's label becomes a spinner inside the same button.
  Success turns the top symbol into a checkmark with one bounce, then the next step
  slides in.
- Failure: the field shakes once; the server's message appears in one line under it.

## Steps

### 1. Welcome

App icon, "Add your mail account", "Mail and calendar, together.", one field
"Email Address", button "Continue". (Cleanism bans "Welcome to…" headlines.) Under the field a text link
"Import from This Mac" opens step 1b. Next to it a second quiet text link, "Import from
Another Mac", opens the file import from Settings › Accounts (open panel for a
`.macalaccounts` file, passphrase, account list; `Accounts/AccountTransferViews.swift`).
Imported accounts go to step 3.

### 1b. Import from This Mac

The existing import list (`Accounts/ImportAccountsView.swift`) in the onboarding frame.
Full Disk Access is asked only here. Imported accounts go to step 3.

### 2. Sign in

The provider comes from the address, then from MX records:

| Signal | Path |
|---|---|
| `gmail.com`, `googlemail.com`, MX at `google.com` / `googlemail.com` | Gmail |
| `outlook.com`, `hotmail.*`, `live.*`, `msn.com`, MX at `*.protection.outlook.com` | Microsoft |
| anything else | Autodiscovery |

- **Gmail:** "Sign in with an app password." A "Create App Password" button opens
  Google's page; the field accepts the four space-separated groups as pasted. One line
  says app passwords need 2-Step Verification.
- **Microsoft:** one button, "Sign In with Microsoft", opens the browser. The window
  shows "Waiting for the sign-in in your browser…" until it returns.
- **Autodiscovery,** first hit wins:
  1. `https://autoconfig.<domain>/mail/config-v1.1.xml`
  2. `https://<domain>/.well-known/autoconfig/mail/config-v1.1.xml`
  3. Thunderbird ISPDB, `https://autoconfig.thunderbird.net/v1.1/<domain>`
  4. ISPDB again for the MX host's domain (custom domains on a big provider)
  5. RFC 6186 SRV: `_imaps._tcp.<domain>`, `_submission._tcp.<domain>`
  6. Guess `imap.<domain>` / `smtp.<domain>` and probe 993 and 465/587

  Found: only a password field, with the found servers in one secondary line
  ("imap.example.com · smtp.example.com"). Not found: the manual server form, reached
  also from a "Configure Manually" link.

Verification uses the existing `AppModel.verifyAndAdd`. A saved account with an SMTP
warning shows the warning on step 3 next to that account.

### 3. Accounts

Added accounts as rows: address, checkmark, warning if any. Buttons "Add Another"
(back to step 1 with an empty field) and "Continue".

### 4. Calendar and Contacts

Shown once (`UserDefaults` flag), skipped if both are already decided. Two rows, each
with its own "Allow" button that triggers the system prompt right there:

- Calendars: "Invitations, availability and Today use your calendars."
- Contacts: "Suggest addresses while you write."

"Continue" when done, "Not Now" to skip. The Calendar tab's access view and the lazy
Contacts request stay as fallbacks.

### 5. Handoff

"Downloading your mail…" with a live count from the first sync. When the Inbox has its
first page stored:

1. The column fades out.
2. The window animates its frame from 480 × 540 to the main window's saved or default
   frame (`NSWindow.setFrame(_:display:animate:)`).
3. The main UI fades in, the sidebar slides in from the left, the Inbox is already
   filled.

No "You're all set" screen.

## Afterwards

- Onboarding shows again whenever the last account is removed.
- Settings › Accounts › "+" reuses steps 1–3 as a sheet, so there is one account flow.
- The current `AddAccountSheet` chooser goes away.
