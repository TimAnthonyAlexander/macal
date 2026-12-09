import MacalKit
import SwiftUI

/// App-wide actions shared by the File menu and the command palette.
enum AppCommand: CaseIterable {
    case newMessage, newEvent, getNewMail, settings

    var title: String {
        switch self {
        case .newMessage: "New Message"
        case .newEvent: "New Event"
        case .getNewMail: "Get New Mail"
        case .settings: "Settings"
        }
    }

    var symbol: String {
        switch self {
        case .newMessage: "square.and.pencil"
        case .newEvent: "calendar.badge.plus"
        case .getNewMail: "tray.and.arrow.down"
        case .settings: "gearshape"
        }
    }

    /// The shortcut as the menu bar shows it. ⌘N is New Event while the calendar is in front.
    func shortcutLabel(_ model: AppModel) -> String? {
        switch self {
        case .newMessage: model.selection == .calendar ? nil : "⌘N"
        case .newEvent: model.selection == .calendar ? "⌘N" : nil
        case .getNewMail: "⇧⌘N"
        case .settings: "⌘,"
        }
    }

    func isEnabled(_ model: AppModel) -> Bool {
        switch self {
        case .newMessage, .getNewMail: !model.accounts.isEmpty
        case .newEvent: model.calendarStore.access == .granted
        case .settings: true
        }
    }

    /// Runs the command. New Message hands its request to `compose`; New Event switches to
    /// the calendar and opens its event editor.
    func run(_ model: AppModel, compose: (ComposeRequest) -> Void, openSettings: () -> Void = {}) {
        switch self {
        case .newMessage: compose(.new(accountID: model.defaultComposeAccountID()))
        case .newEvent:
            model.selection = .calendar
            model.palette.request(.newEvent)
        case .getNewMail: model.refresh()
        case .settings: openSettings()
        }
    }
}
