import Foundation
import MacalKit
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
    /// The event's availability is "free", so it doesn't block time.
    var isFree = false
    /// The user declined the invitation.
    var isDeclined = false
    /// An invitation someone else organizes; only they can move it.
    var isInvitation = false

    /// The event can't be changed here: its calendar is read-only, or it is an invitation
    /// organized by someone else. Matches `EventDetails.isReadOnly`.
    var isReadOnly: Bool { !isEditable || isInvitation }

    /// This event with another timing, for drawing where a drag would put it.
    func moved(to timing: EventTiming) -> CalendarEvent {
        CalendarEvent(
            id: id, eventIdentifier: eventIdentifier, title: title, start: timing.start, end: timing.end,
            isAllDay: timing.isAllDay, calendarID: calendarID, calendarTitle: calendarTitle, color: color,
            location: location, notes: notes, url: url, isRecurring: isRecurring, isEditable: isEditable,
            isFree: isFree, isDeclined: isDeclined, isInvitation: isInvitation
        )
    }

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

/// What creating, moving and copying an event write: the event view's simpler sibling.
struct EventDraft {
    /// The occurrence being changed, or nil for a new event.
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

/// What the event view shows besides the editable fields, read from EventKit when it opens.
struct EventDetails {
    var fields: EventFields
    /// The event's own time zone when its times differ from the system's; nil otherwise and
    /// for all-day events.
    var otherTimeZone: TimeZone?
    /// The organizer first, then the invitees. Empty for events without invitees.
    var attendees: [EventAttendee]
    /// The calendar is read-only, or the event is an invitation someone else organizes.
    var isReadOnly: Bool
    /// The calendar allows deleting the event.
    var canDelete: Bool
    /// The user is invited and hasn't answered.
    var needsAnswer: Bool
    /// The iCalendar UID, matched against invitations in mail.
    var externalID: String?
    var isRecurring: Bool
}

struct EventAttendee: Identifiable, Hashable {
    let id: String
    let name: String
    let isOrganizer: Bool
    let isCurrentUser: Bool
    /// "Accepted", "Declined", "Maybe", "No response" or "Organizer"; nil when unknown.
    let status: String?
}
