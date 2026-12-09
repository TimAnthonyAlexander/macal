import Foundation
import MacalKit
import Observation
import SwiftUI

/// The ⌘K command palette of the main window: whether it is open, the mail list it acts on,
/// recent use for ranking, and the calendar navigation it asks for. One instance, on `AppModel`.
@MainActor
@Observable
final class CommandPalette {
    /// Something the calendar view should do when it next shows: switch view, show a day, or
    /// open the editor for a new event.
    struct CalendarRequest: Equatable {
        enum Kind: Equatable {
            case mode(CalendarMode)
            case day(Date)
            /// The day view on a date, whatever view was shown before (Today's events).
            case dayView(Date)
            case newEvent
        }

        let id = UUID()
        let kind: Kind
    }

    private(set) var isPresented = false
    /// Set by the palette and cleared by `CalendarRootView` once handled.
    var calendarRequest: CalendarRequest?
    private(set) var history: PaletteHistory

    /// The mail list in front when the palette opened; mail commands act on its selection.
    @ObservationIgnored private(set) weak var mail: MailController?

    /// Every source the palette shows, in the order of equal-ranked items.
    let sources: [any PaletteSource] = [
        MailCommandSource(),
        AppCommandSource(),
        NavigationSource(),
        CalendarSource(),
        MessagesSource(),
    ]

    @ObservationIgnored private let defaults: UserDefaults
    private static let historyKey = "palette.history"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        history = defaults.data(forKey: Self.historyKey)
            .flatMap { try? JSONDecoder().decode(PaletteHistory.self, from: $0) } ?? PaletteHistory()
    }

    func toggle(mail: MailController?) {
        if isPresented {
            dismiss()
        } else {
            self.mail = mail
            isPresented = true
        }
    }

    func dismiss() {
        isPresented = false
        mail = nil
    }

    func request(_ kind: CalendarRequest.Kind) {
        calendarRequest = CalendarRequest(kind: kind)
    }

    /// Closes the palette and runs `item`, counting it toward recent use.
    func run(_ item: PaletteItem) {
        dismiss()
        if item.recordsUse {
            history.record(item.id)
            if let data = try? JSONEncoder().encode(history) {
                defaults.set(data, forKey: Self.historyKey)
            }
        }
        item.run()
    }

    /// Every source's fixed items, ranked for `query`.
    func rankedItems(for query: String, in context: PaletteContext) -> [PaletteItem] {
        let items = sources.flatMap { $0.items(in: context) }
        return PaletteRanking.rank(
            items, query: query, history: history,
            id: \.id, title: \.title, keywords: \.keywords)
    }

    /// Every source's results for the typed text, in source order.
    func results(for query: String, in context: PaletteContext) async -> [PaletteItem] {
        var results: [PaletteItem] = []
        for source in sources {
            results += await source.results(for: query, in: context)
            if Task.isCancelled { break }
        }
        return results
    }
}

extension FocusedValues {
    /// The palette of the key main window; nil while any other window is key.
    @Entry var commandPalette: CommandPalette?
}
