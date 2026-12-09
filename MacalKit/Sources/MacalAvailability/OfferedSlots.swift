import Foundation

/// Matches a date clicked in a reply against the times the user offered earlier.
public enum OfferedSlots {
    /// Time ranges in a sent message's own text: dates with a detected duration, such as the
    /// lines Insert Availability writes. Quoted lines ("> …") are skipped.
    public static func ranges(inSentText text: String) -> [DateInterval] {
        let own = text.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix(">") }
            .joined(separator: "\n")
        return DateDetection.dates(in: own)
            .filter { $0.duration > 0 }
            .map { DateInterval(start: $0.date, duration: $0.duration) }
    }

    /// The event time for a clicked date. When it falls inside an offered range, the slot
    /// starting there: the whole range if it starts there and the click names no end, else
    /// the detected duration or one slot length, never past the range's end. Otherwise the
    /// detected duration, or one slot length. Nil for a date without a time.
    public static func eventInterval(
        for link: DateLink, offered: [DateInterval], slotMinutes: Int
    ) -> DateInterval? {
        guard link.hasTime else { return nil }
        let slotLength = TimeInterval(max(1, slotMinutes) * 60)
        if let range = offered.first(where: { $0.start <= link.start && link.start < $0.end }) {
            if range.start == link.start, link.duration == 0 {
                return range
            }
            let end = link.start.addingTimeInterval(link.duration > 0 ? link.duration : slotLength)
            return DateInterval(start: link.start, end: min(end, range.end))
        }
        return DateInterval(start: link.start, duration: link.duration > 0 ? link.duration : slotLength)
    }

    /// The new event a clicked date suggests: the message's subject as title, the time from
    /// `eventInterval` (a date without a time becomes an all-day event on that day), and the
    /// sender in the notes.
    public static func suggestedEvent(
        for link: DateLink, subject: String, sender: String, offered: [DateInterval], slotMinutes: Int,
        calendar: Calendar
    ) -> SuggestedEvent {
        let title = subject.trimmingCharacters(in: .whitespacesAndNewlines)
        let notes = sender.isEmpty ? "" : "From: \(sender)"
        guard let interval = eventInterval(for: link, offered: offered, slotMinutes: slotMinutes) else {
            let day = calendar.startOfDay(for: link.start)
            return SuggestedEvent(title: title, start: day, end: day, isAllDay: true, notes: notes)
        }
        return SuggestedEvent(title: title, start: interval.start, end: interval.end, isAllDay: false, notes: notes)
    }
}

/// What the event editor opens with after a date in a message is clicked.
public struct SuggestedEvent: Sendable, Hashable {
    public var title: String
    public var start: Date
    public var end: Date
    /// For all-day events `start` and `end` are the start of the same day.
    public var isAllDay: Bool
    public var notes: String

    public init(title: String, start: Date, end: Date, isAllDay: Bool, notes: String) {
        self.title = title
        self.start = start
        self.end = end
        self.isAllDay = isAllDay
        self.notes = notes
    }
}
