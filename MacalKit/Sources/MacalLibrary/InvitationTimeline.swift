import Foundation

/// The geometry of the invitation card's time strip: which hours it shows and what overlaps.
public enum InvitationTimeline {
    /// The hours the strip shows for an invite from `start` to `end`: one hour before and after,
    /// on whole hours, at least `minimumHours` long, kept within the invite's day. An invite
    /// longer than the day shows its own day only.
    public static func window(start: Date, end: Date, calendar: Calendar, minimumHours: Int = 4) -> DateInterval {
        let dayStart = calendar.startOfDay(for: start)
        let dayEnd = calendar.date(byAdding: .day, value: 1, to: dayStart) ?? dayStart.addingTimeInterval(86_400)
        let clampedEnd = min(max(end, start), dayEnd)
        var lower = calendar.dateInterval(of: .hour, for: start)?.start ?? start
        lower = calendar.date(byAdding: .hour, value: -1, to: lower) ?? lower
        var upper = calendar.dateInterval(of: .hour, for: clampedEnd)?.start ?? clampedEnd
        if upper < clampedEnd { upper = calendar.date(byAdding: .hour, value: 1, to: upper) ?? clampedEnd }
        upper = calendar.date(byAdding: .hour, value: 1, to: upper) ?? upper
        // Widen by whole hours, earlier first, until the minimum is reached.
        var widenEarlier = true
        while upper.timeIntervalSince(lower) < TimeInterval(minimumHours * 3600) {
            if widenEarlier {
                lower = lower.addingTimeInterval(-3600)
            } else {
                upper = upper.addingTimeInterval(3600)
            }
            widenEarlier.toggle()
        }
        // Shift back inside the day, then cut what still does not fit.
        if lower < dayStart {
            upper = upper.addingTimeInterval(dayStart.timeIntervalSince(lower))
            lower = dayStart
        }
        if upper > dayEnd {
            lower = max(dayStart, lower.addingTimeInterval(-upper.timeIntervalSince(dayEnd)))
            upper = dayEnd
        }
        return DateInterval(start: lower, end: max(lower, upper))
    }

    /// Whether two time ranges share time (touching ends do not).
    public static func overlaps(_ start: Date, _ end: Date, _ otherStart: Date, _ otherEnd: Date) -> Bool {
        start < otherEnd && otherStart < end
    }

    /// Where `date` sits in `window`, from 0 to 1.
    public static func fraction(of date: Date, in window: DateInterval) -> Double {
        guard window.duration > 0 else { return 0 }
        return min(1, max(0, date.timeIntervalSince(window.start) / window.duration))
    }
}
