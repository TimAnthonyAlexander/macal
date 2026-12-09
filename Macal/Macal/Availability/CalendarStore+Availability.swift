import Foundation
import MacalKit

extension CalendarStore {
    /// Events in the visible calendars as busy time for Insert Availability.
    func busyEvents(in interval: DateInterval) -> [BusyEvent] {
        events(in: interval).map {
            BusyEvent(start: $0.start, end: $0.end, isAllDay: $0.isAllDay, isFree: $0.isFree, isDeclined: $0.isDeclined)
        }
    }

    /// Creates an event in the default calendar, filled in from a clicked date, for the event
    /// view to open. Nil and `error` set on failure.
    func createEvent(for suggestion: SuggestedEvent) -> CalendarEvent? {
        createEvent(
            at: EventTiming(start: suggestion.start, end: suggestion.end, isAllDay: suggestion.isAllDay),
            title: suggestion.title, notes: suggestion.notes)
    }
}
