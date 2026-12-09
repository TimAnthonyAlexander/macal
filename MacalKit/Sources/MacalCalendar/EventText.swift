import Foundation

/// The plain-text form of an event, put on the system pasteboard when it is copied.
public enum EventText {
    /// The title, then when it happens, then the location and calendar when known, one per line.
    public static func describe(
        title: String,
        timing: EventTiming,
        location: String?,
        calendarTitle: String?,
        calendar: Calendar,
        locale: Locale = .autoupdatingCurrent
    ) -> String {
        var lines = [title]
        lines.append(when(timing, calendar: calendar, locale: locale))
        if let location, !location.isEmpty { lines.append(location) }
        if let calendarTitle, !calendarTitle.isEmpty { lines.append("Calendar: \(calendarTitle)") }
        return lines.joined(separator: "\n")
    }

    static func when(_ timing: EventTiming, calendar: Calendar, locale: Locale) -> String {
        var dayStyle = Date.FormatStyle(date: .complete, time: .omitted, locale: locale, calendar: calendar)
        dayStyle.timeZone = calendar.timeZone
        var timeStyle = Date.FormatStyle(date: .omitted, time: .shortened, locale: locale, calendar: calendar)
        timeStyle.timeZone = calendar.timeZone

        if timing.isAllDay {
            let days = timing.allDayRange(in: calendar)
            if days.first == days.last {
                return "\(days.first.formatted(dayStyle)), all day"
            }
            return "\(days.first.formatted(dayStyle)) to \(days.last.formatted(dayStyle)), all day"
        }
        let start = timing.start, end = timing.end
        if calendar.isDate(start, inSameDayAs: end) {
            return "\(start.formatted(dayStyle)), \(start.formatted(timeStyle)) to \(end.formatted(timeStyle))"
        }
        return "\(start.formatted(dayStyle)), \(start.formatted(timeStyle)) to "
            + "\(end.formatted(dayStyle)), \(end.formatted(timeStyle))"
    }
}
