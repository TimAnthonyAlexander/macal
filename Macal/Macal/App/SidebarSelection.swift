import Foundation
import MacalKit

/// What the sidebar has selected. Persisted by its raw value so it survives relaunches.
enum SidebarSelection: String, Hashable, CaseIterable {
    /// Today's agenda and mail from the people in it.
    case today
    /// Unified across all accounts.
    case inbox, sent, junk
    case calendar
    /// The per-account folder browser.
    case mailboxes

    /// The folder role of the unified mail items.
    var role: FolderRole? {
        switch self {
        case .inbox: .inbox
        case .sent: .sent
        case .junk: .junk
        case .today, .calendar, .mailboxes: nil
        }
    }

    var title: String {
        switch self {
        case .today: "Today"
        case .inbox: "Inbox"
        case .sent: "Sent"
        case .junk: "Junk"
        case .calendar: "Calendar"
        case .mailboxes: "Mailboxes"
        }
    }

    var symbol: String {
        switch self {
        case .today: "sun.max"
        case .inbox: "tray"
        case .sent: "paperplane"
        case .junk: "xmark.bin"
        case .calendar: "calendar"
        case .mailboxes: "tray.2"
        }
    }
}
