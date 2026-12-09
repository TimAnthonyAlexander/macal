import Foundation

/// Where a dragged event lands, as plain values. The grids turn pointer positions into a
/// `Grab` and a `Place`; this turns those into the event's new timing.
public enum EventMove {
    /// The part of the event the drag started on.
    public enum Grab: Sendable, Hashable {
        /// A timed piece in the hour grid, by the moment its top edge stands for. For an event
        /// that crosses midnight that is the start of the day the piece is drawn on.
        case piece(start: Date)
        /// An all-day bar or a month line, on this day.
        case day(Date)
    }

    /// Where the drag ends.
    public enum Place: Sendable, Hashable {
        /// The hour grid: the grabbed piece's top edge (or the pointer, when the drag started
        /// outside the grid) at this moment.
        case time(Date)
        /// The all-day row, on this day.
        case allDayRow(Date)
        /// A month cell: the event moves by whole days and keeps its kind.
        case day(Date)
    }

    /// How long an all-day event dropped into the hour grid becomes.
    public static let defaultDuration: TimeInterval = 3600

    /// The timing of `timing` dragged from `grab` to `place`.
    ///
    /// - Month cells move the event by the days between the grabbed day and the drop day:
    ///   timed events keep their time of day and duration, all-day events their number of days.
    /// - The all-day row does the same for events already drawn there (all-day events and
    ///   timed ones of 24 hours or more). A shorter timed event becomes all-day on that day.
    /// - The hour grid moves a grabbed timed piece by as much as its top edge moved, keeping the
    ///   duration, so a piece of an event that crosses midnight moves the whole event. An
    ///   all-day event becomes a `defaultDuration` event at the drop time; a timed event of
    ///   24 hours or more keeps its duration and starts there.
    public static func timing(
        _ timing: EventTiming, grabbed grab: Grab, droppedAt place: Place, calendar: Calendar
    ) -> EventTiming {
        switch place {
        case .day(let day):
            return shifting(timing, byDaysFrom: grabbedDay(grab, calendar: calendar), to: day, calendar: calendar)
        case .allDayRow(let day):
            if isInAllDayRow(timing) {
                return shifting(timing, byDaysFrom: grabbedDay(grab, calendar: calendar), to: day, calendar: calendar)
            }
            let first = calendar.startOfDay(for: day)
            return EventTiming(start: first, end: first, isAllDay: false)
                .settingAllDay(true, calendar: calendar)
        case .time(let time):
            switch grab {
            case .piece(let pieceStart) where !timing.isAllDay:
                return movingPiece(timing, from: pieceStart, to: time, calendar: calendar)
            case .piece, .day:
                if timing.isAllDay {
                    return EventTiming(start: time, end: time.addingTimeInterval(defaultDuration), isAllDay: false)
                }
                return timing.movingStart(to: time, calendar: calendar)
            }
        }
    }

    /// True when `new` puts the event where `old` already has it: the same days for all-day
    /// events (EventKit's two ways of writing the end count as one), the same times otherwise.
    public static func isUnchanged(_ new: EventTiming, from old: EventTiming, calendar: Calendar) -> Bool {
        guard new.isAllDay == old.isAllDay else { return false }
        if new.isAllDay {
            let lhs = new.allDayRange(in: calendar), rhs = old.allDayRange(in: calendar)
            return lhs.first == rhs.first && lhs.last == rhs.last
        }
        return new.start == old.start && new.end == old.end
    }

    /// Drawn as a bar in the all-day row: all-day, or timed and at least a day long.
    static func isInAllDayRow(_ timing: EventTiming) -> Bool {
        timing.isAllDay || timing.duration >= 24 * 60 * 60
    }

    private static func grabbedDay(_ grab: Grab, calendar: Calendar) -> Date {
        switch grab {
        case .piece(let start): calendar.startOfDay(for: start)
        case .day(let day): calendar.startOfDay(for: day)
        }
    }

    /// Moves by the number of calendar days from `from` to `to`, keeping the wall-clock start.
    private static func shifting(_ timing: EventTiming, byDaysFrom from: Date, to: Date, calendar: Calendar) -> EventTiming {
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: from), to: calendar.startOfDay(for: to)).day ?? 0
        let start = calendar.date(byAdding: .day, value: days, to: timing.start) ?? timing.start
        return timing.movingStart(to: start, calendar: calendar)
    }

    /// Moves the event as far as its piece moved: whole days keep the wall-clock start, the
    /// rest is the change in the piece's time of day.
    private static func movingPiece(_ timing: EventTiming, from old: Date, to new: Date, calendar: Calendar) -> EventTiming {
        let oldDay = calendar.startOfDay(for: old), newDay = calendar.startOfDay(for: new)
        let days = calendar.dateComponents([.day], from: oldDay, to: newDay).day ?? 0
        let shifted = calendar.date(byAdding: .day, value: days, to: timing.start) ?? timing.start
        let offset = new.timeIntervalSince(newDay) - old.timeIntervalSince(oldDay)
        return timing.movingStart(to: shifted.addingTimeInterval(offset), calendar: calendar)
    }
}

// MARK: - Grid geometry

extension EventMove {
    /// The column under `x` (0 at the first column's left edge), clamped to `0..<count`.
    public static func column(atX x: Double, columnWidth: Double, count: Int) -> Int {
        guard count > 0, columnWidth > 0 else { return 0 }
        return min(max(0, Int((x / columnWidth).rounded(.down))), count - 1)
    }

    /// The month cell under a point, as an index into the 7-wide grid, clamped to it.
    public static func cell(atX x: Double, y: Double, cellWidth: Double, cellHeight: Double, columns: Int, rows: Int) -> Int {
        let column = column(atX: x, columnWidth: cellWidth, count: columns)
        let row = self.column(atX: y, columnWidth: cellHeight, count: rows)
        return row * columns + column
    }

    /// `minutes` rounded to the nearest `step`.
    public static func snapped(_ minutes: Double, step: Double = 15) -> Double {
        (minutes / step).rounded() * step
    }

    /// Where a dragged piece's top edge lands: its old start plus the drag, snapped to `step`
    /// and kept on its day. A piece that is the whole event (`length` minutes long) stays
    /// entirely on the day; a piece of an event crossing midnight only keeps its top on it.
    public static func pieceStartMinute(
        from startMinute: Double, movedBy deltaMinutes: Double, length: Double, isWholeEvent: Bool, step: Double = 15
    ) -> Double {
        let latest = isWholeEvent ? 1440 - max(length, step) : 1440 - step
        return min(max(0, snapped(startMinute + deltaMinutes, step: step)), max(0, latest))
    }

    /// Where an event dragged in from the all-day row starts: the pointer's minute, rounded
    /// down to `step`, so that `length` minutes still fit on the day.
    public static func dropStartMinute(atMinute minute: Double, length: Double = 60, step: Double = 15) -> Double {
        let rounded = (minute / step).rounded(.down) * step
        return min(max(0, rounded), max(0, 1440 - length))
    }
}
