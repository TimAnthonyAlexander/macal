import Foundation
import SwiftUI

/// A read-only snapshot of one event occurrence, decoupled from EventKit so views can be
/// rendered from any source (EventKit in the app, in-memory samples in previews).
struct CalendarEvent: Identifiable, Hashable {
    /// Unique per occurrence: recurring events share `eventIdentifier` but not `start`.
    let id: String
    let eventIdentifier: String?
    let title: String
    let start: Date
    let end: Date
    let isAllDay: Bool
    let calendarID: String
    let calendarTitle: String
    let color: Color
    let location: String?
    let notes: String?
    let url: URL?
    let isRecurring: Bool
    let isEditable: Bool

    var displayTitle: String {
        title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "New Event" : title
    }

    /// All-day events and timed events lasting a full day or longer go in the all-day row.
    var belongsInAllDayRow: Bool {
        isAllDay || end.timeIntervalSince(start) >= 24 * 60 * 60
    }

    /// Start of the first and last calendar day this event covers.
    func dayRange(in calendar: Calendar) -> (first: Date, last: Date) {
        let first = calendar.startOfDay(for: start)
        // EventKit reports all-day ends as 23:59:59 or as the next midnight; both mean the
        // previous day is the last one covered.
        let lastInstant = max(start, end.addingTimeInterval(-1))
        return (first, calendar.startOfDay(for: lastInstant))
    }
}

struct CalendarInfo: Identifiable, Hashable {
    let id: String
    let title: String
    let color: Color
    let allowsModifications: Bool
}

struct CalendarSourceGroup: Identifiable, Hashable {
    let id: String
    let title: String
    /// Human-readable account type, for example "iCloud" or "Exchange".
    let typeName: String
    let calendars: [CalendarInfo]
}

enum CalendarMode: String, CaseIterable, Identifiable {
    case day, week, month

    var id: String { rawValue }

    var label: String {
        switch self {
        case .day: "Day"
        case .week: "Week"
        case .month: "Month"
        }
    }
}

/// Editable form state for creating or updating an event.
struct EventDraft: Identifiable {
    let id = UUID()
    /// The occurrence being edited, or nil for a new event.
    var original: CalendarEvent?
    var title: String = ""
    var isAllDay: Bool = false
    var start: Date
    var end: Date
    var calendarID: String?
    var location: String = ""
    var notes: String = ""

    init(start: Date, end: Date, isAllDay: Bool = false, calendarID: String?) {
        self.start = start
        self.end = end
        self.isAllDay = isAllDay
        self.calendarID = calendarID
    }

    init(event: CalendarEvent) {
        original = event
        title = event.title
        isAllDay = event.isAllDay
        start = event.start
        end = event.end
        calendarID = event.calendarID
        location = event.location ?? ""
        notes = event.notes ?? ""
    }

    var isNew: Bool { original == nil }
}

/// The two ways a change to a repeating event can apply.
enum RecurrenceSpan {
    case thisEvent, futureEvents
}
