import Foundation
import MacalMIME

/// The words on the invitation card.
public struct InvitationFormatting: Sendable {
    public var timeZone: TimeZone
    public var locale: Locale
    /// Dates outside this date's year show the year.
    public var now: Date

    public init(timeZone: TimeZone = .autoupdatingCurrent, locale: Locale = .autoupdatingCurrent, now: Date = Date()) {
        self.timeZone = timeZone
        self.locale = locale
        self.now = now
    }

    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        calendar.locale = locale
        return calendar
    }

    /// "Tue, Dec 15, 3:00 – 4:00 PM"; across days "Tue, Dec 15, 11:00 PM – Wed, Dec 16, 1:00 AM";
    /// all-day "Thu, Dec 24" or "Thu, Dec 24 – Fri, Dec 25" (`end` is exclusive).
    public func timeText(start: Date, end: Date, isAllDay: Bool) -> String {
        if isAllDay {
            let last = max(start, calendar.date(byAdding: .day, value: -1, to: end) ?? start)
            let first = dayText(start)
            return calendar.isDate(start, inSameDayAs: last) ? first : first + " – " + dayText(last)
        }
        if end <= start { return dayText(start) + ", " + time(start) }
        if calendar.isDate(start, inSameDayAs: end) {
            return dayText(start) + ", " + timeRange(start, end)
        }
        return dayText(start) + ", " + time(start) + " – " + dayText(end) + ", " + time(end)
    }

    /// The same times in the organizer's zone: "9:00 – 10:00 AM in New York".
    public func organizerTimeText(start: Date, end: Date, zone: TimeZone) -> String {
        var other = self
        other.timeZone = zone
        let range: String
        if end <= start {
            range = other.time(start)
        } else if other.calendar.isDate(start, inSameDayAs: end) {
            range = other.timeRange(start, end)
        } else {
            range = other.time(start) + " – " + other.time(end)
        }
        let sameDay = other.calendar.dateComponents([.year, .month, .day], from: start)
            == calendar.dateComponents([.year, .month, .day], from: start)
        let day = sameDay ? "" : other.dayText(start) + ", "
        return day + range + " in " + Self.place(of: zone, at: start, locale: locale)
    }

    /// "New York" for America/New_York; "GMT+2" for a zone known only by its offset.
    public static func place(of zone: TimeZone, at date: Date, locale: Locale) -> String {
        let identifier = zone.identifier
        if identifier.contains("/"), !identifier.hasPrefix("Etc/"),
           let city = identifier.split(separator: "/").last {
            return city.replacingOccurrences(of: "_", with: " ")
        }
        let seconds = zone.secondsFromGMT(for: date)
        let hours = abs(seconds) / 3600, minutes = abs(seconds) % 3600 / 60
        let sign = seconds < 0 ? "-" : "+"
        return seconds == 0 ? "GMT" : minutes == 0 ? "GMT\(sign)\(hours)" : String(format: "GMT%@%d:%02d", sign, hours, minutes)
    }

    /// One line per change of an update: "Was Tue, Dec 15, 3:00 – 4:00 PM", "Location was Room 4.12".
    public func changeText(_ change: InvitationChange) -> String {
        switch change {
        case .time(let oldStart, let oldEnd, let oldIsAllDay):
            guard let oldStart else { return "Time changed" }
            return "Was " + timeText(start: oldStart, end: oldEnd ?? oldStart, isAllDay: oldIsAllDay)
        case .location(let old):
            return old.map { "Location was \($0)" } ?? "Location added"
        case .title(let old):
            return old.map { "Title was \($0)" } ?? "Title added"
        case .recurrence(let old):
            return old == nil ? "Now repeats" : "Repeat changed"
        }
    }

    public func answerText(_ answer: InvitationReply.Answer) -> String {
        switch answer {
        case .accept: "Accepted"
        case .maybe: "Maybe"
        case .decline: "Declined"
        }
    }

    func dayText(_ date: Date) -> String {
        var style = Date.FormatStyle(date: .omitted, time: .omitted, locale: locale, calendar: calendar, timeZone: timeZone)
            .weekday(.abbreviated).month(.abbreviated).day()
        if calendar.component(.year, from: date) != calendar.component(.year, from: now) {
            style = style.year()
        }
        return date.formatted(style)
    }

    func time(_ date: Date) -> String {
        date.formatted(Date.FormatStyle(date: .omitted, time: .shortened, locale: locale, calendar: calendar, timeZone: timeZone))
    }

    func timeRange(_ start: Date, _ end: Date) -> String {
        let formatter = DateIntervalFormatter()
        formatter.locale = locale
        formatter.calendar = calendar
        formatter.timeZone = timeZone
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        return formatter.string(from: start, to: end)
    }
}
