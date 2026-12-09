import Foundation

/// The calendar's days and weeks as one unbounded strip of whole numbers, so the grids can
/// scroll continuously. Day 0 and week 0 start on the first weekday of the week holding
/// January 1, 2001; earlier days have negative indices. Week `w` holds days `7w ..< 7w + 7`.
public struct CalendarStrip: Sendable, Equatable {
    public let calendar: Calendar
    /// The start of day 0.
    public let origin: Date

    public init(calendar: Calendar) {
        self.calendar = calendar
        let reference = calendar.startOfDay(for: Date(timeIntervalSinceReferenceDate: 0))
        origin = calendar.dateInterval(of: .weekOfYear, for: reference)?.start ?? reference
    }

    /// The start of day `index`.
    public func day(_ index: Int) -> Date {
        calendar.date(byAdding: .day, value: index, to: origin) ?? origin
    }

    /// The index of the day holding `date`.
    public func dayIndex(of date: Date) -> Int {
        calendar.dateComponents([.day], from: origin, to: calendar.startOfDay(for: date)).day ?? 0
    }

    /// The index of the week holding `date`.
    public func weekIndex(of date: Date) -> Int {
        Self.floorDivide(dayIndex(of: date), 7)
    }

    /// The first day of week `index`.
    public func weekStart(_ index: Int) -> Date {
        day(index * 7)
    }

    /// The index of the week holding the first day of `date`'s month: the top row that shows
    /// that month the way a fixed month grid does.
    public func monthTopWeek(for date: Date) -> Int {
        weekIndex(of: calendar.dateInterval(of: .month, for: date)?.start ?? date)
    }

    /// The month that fills most of a month grid whose top row is week `position` (fractional
    /// while scrolling) and which shows `visibleWeeks` rows. Each visible day counts by how
    /// much of its row is on screen; a tie goes to the earlier month. Returns the month's
    /// first day.
    public func focusMonth(topWeek position: Double, visibleWeeks: Int) -> Date {
        var weights: [Int: Double] = [:]
        var starts: [Int: Date] = [:]
        let end = position + Double(visibleWeeks)
        for week in StripScroll.visible(position, count: visibleWeeks) {
            let shown = min(Double(week + 1), end) - max(Double(week), position)
            guard shown > 0 else { continue }
            for weekday in 0..<7 {
                let parts = calendar.dateComponents([.year, .month], from: day(week * 7 + weekday))
                let key = (parts.year ?? 0) * 12 + (parts.month ?? 1) - 1
                weights[key, default: 0] += shown
                if starts[key] == nil {
                    starts[key] = calendar.date(from: DateComponents(year: parts.year, month: parts.month, day: 1))
                }
            }
        }
        let best = weights.max { lhs, rhs in
            abs(lhs.value - rhs.value) > 1e-9 ? lhs.value < rhs.value : lhs.key > rhs.key
        }
        return best.flatMap { starts[$0.key] } ?? weekStart(Int(position.rounded(.down)))
    }

    /// `value / divisor` rounded toward negative infinity.
    static func floorDivide(_ value: Int, _ divisor: Int) -> Int {
        let quotient = value / divisor
        return value % divisor != 0 && (value < 0) != (divisor < 0) ? quotient - 1 : quotient
    }
}

/// Position math for a scrolling strip. A position is the strip index at the leading edge of
/// the view (the leftmost day column, or the top week row), fractional while scrolling.
public enum StripScroll {
    /// The units at least partly in view when `count` of them fit.
    public static func visible(_ position: Double, count: Int) -> Range<Int> {
        let first = Int(position.rounded(.down))
        let end = Int((position + Double(count)).rounded(.up))
        return first..<max(first + 1, end)
    }

    /// The unit under a point `offset` points from the view's leading edge, clamped to the
    /// units in view.
    public static func unit(at offset: Double, position: Double, unitLength: Double, count: Int) -> Int {
        let shown = visible(position, count: count)
        guard unitLength > 0 else { return shown.lowerBound }
        let raw = Int((position + offset / unitLength).rounded(.down))
        return min(max(raw, shown.lowerBound), shown.upperBound - 1)
    }

    /// Moves `direction` periods along a strip divided into periods of `period` units (weeks
    /// of 7 days): to the next or previous period start, so a position between two starts
    /// lands on one again.
    public static func alignedStep(from position: Int, by direction: Int, period: Int) -> Int {
        guard period > 0, direction != 0 else { return position }
        if direction > 0 {
            return (CalendarStrip.floorDivide(position, period) + direction) * period
        }
        let ceiling = -CalendarStrip.floorDivide(-position, period)
        return (ceiling + direction) * period
    }

    /// Where an animated jump to `target` starts: the current position when it is close, else
    /// `maxDistance` before the target on the side it comes from, so a long jump animates only
    /// its last part.
    public static func animationStart(from position: Double, to target: Double, maxDistance: Double) -> Double {
        let distance = target - position
        guard abs(distance) > maxDistance else { return position }
        return distance > 0 ? target - maxDistance : target + maxDistance
    }

    /// Whole units a mouse wheel notch moves: one to three, by how far the wheel turned.
    /// A positive delta moves the content down or right, toward earlier units.
    public static func wheelSteps(_ delta: Double) -> Int {
        guard delta != 0 else { return 0 }
        let steps = min(3, max(1, Int(abs(delta).rounded())))
        return delta > 0 ? -steps : steps
    }
}

/// The days to load events for: the days in view plus `padding` on each side. Loading again
/// only once fewer than `margin` loaded days are left on a side keeps scrolling from reloading
/// on every day and keeps days in view from ever being unloaded.
public enum CalendarLoadWindow {
    public static func days(loaded: Range<Int>?, visible: Range<Int>, padding: Int, margin: Int) -> Range<Int> {
        if let loaded, loaded.lowerBound <= visible.lowerBound - margin, loaded.upperBound >= visible.upperBound + margin {
            return loaded
        }
        return (visible.lowerBound - padding)..<(visible.upperBound + padding)
    }
}

/// Bringing something into view in a scroll view, as plain numbers.
public enum ScrollReveal {
    /// The offset that shows `top ..< bottom` (content coordinates) in a view showing
    /// `visibleHeight` points from `offset`, with `margin` points around it; nil when it is in
    /// view already. Something taller than the view shows from its top.
    public static func offset(
        showing top: Double, to bottom: Double, from offset: Double, visibleHeight: Double,
        margin: Double, maxOffset: Double
    ) -> Double? {
        guard visibleHeight > 0 else { return nil }
        if top >= offset, bottom <= offset + visibleHeight { return nil }
        let target: Double
        if top < offset || bottom - top + 2 * margin > visibleHeight {
            target = top - margin
        } else {
            target = bottom + margin - visibleHeight
        }
        return min(max(0, target), max(0, maxOffset))
    }
}

/// Turns scroll wheel events into movement along a strip. Trackpad gestures lock to one axis
/// when they start: along the strip they move it (momentum included) and are taken from the
/// view under them, across it they are left alone (the hour grid's vertical scrolling). Mouse
/// wheel notches move whole units. The strip snaps to a whole unit when a gesture ends.
public struct StripScrollTracker: Sendable {
    public enum Axis: Sendable, Equatable {
        case horizontal, vertical
    }

    public enum Phase: Sendable, Equatable {
        case none, mayBegin, began, stationary, changed, ended, cancelled
    }

    public struct Event: Sendable, Equatable {
        public var deltaX: Double
        public var deltaY: Double
        /// Trackpad or Magic Mouse (point deltas) rather than a wheel's line deltas.
        public var isPrecise: Bool
        public var phase: Phase
        public var momentumPhase: Phase
        /// The pointer is over the strip.
        public var isInside: Bool

        public init(deltaX: Double, deltaY: Double, isPrecise: Bool, phase: Phase, momentumPhase: Phase, isInside: Bool) {
            self.deltaX = deltaX
            self.deltaY = deltaY
            self.isPrecise = isPrecise
            self.phase = phase
            self.momentumPhase = momentumPhase
            self.isInside = isInside
        }
    }

    public enum Snap: Sendable, Equatable {
        case none
        /// Snap right away.
        case now
        /// Snap after this many seconds unless another event moves the strip first.
        case after(Double)
    }

    public struct Result: Sendable, Equatable {
        /// The event is taken from the views under it.
        public var consumes = false
        /// Units to move right away (fractional).
        public var move: Double = 0
        /// Whole units to move with an animation.
        public var step = 0
        public var snap = Snap.none

        public init(consumes: Bool = false, move: Double = 0, step: Int = 0, snap: Snap = .none) {
            self.consumes = consumes
            self.move = move
            self.step = step
            self.snap = snap
        }
    }

    /// How long to wait after the fingers lift for momentum to start.
    public static let momentumWait = 0.08
    /// How long a phaseless precise scroll must pause before snapping.
    public static let pauseWait = 0.15

    private enum Lock: Sendable {
        case undecided, along, across
    }

    private var lock = Lock.across

    public init() {}

    /// Handles one event for a strip along `axis` whose units are `unitLength` points long.
    public mutating func handle(_ event: Event, axis: Axis, unitLength: Double) -> Result {
        let along = axis == .vertical ? event.deltaY : event.deltaX
        let across = axis == .vertical ? event.deltaX : event.deltaY
        let length = max(unitLength, 1)

        // Wheels without gesture phases: a mouse wheel (line deltas) or a phaseless precise device.
        if event.phase == .none, event.momentumPhase == .none {
            guard event.isInside, along != 0, abs(along) >= abs(across) else { return Result() }
            if event.isPrecise {
                return Result(consumes: true, move: -along / length, snap: .after(Self.pauseWait))
            }
            return Result(consumes: true, step: StripScroll.wheelSteps(along))
        }

        if event.momentumPhase != .none {
            guard lock == .along else { return Result() }
            switch event.momentumPhase {
            case .ended, .cancelled:
                lock = .across
                return Result(consumes: true, move: -along / length, snap: .now)
            default:
                return Result(consumes: true, move: -along / length)
            }
        }

        switch event.phase {
        case .mayBegin, .began:
            lock = event.isInside ? .undecided : .across
            if event.phase == .mayBegin { return Result() }
            return decideAndMove(along: along, across: across, length: length)
        case .changed, .stationary:
            return decideAndMove(along: along, across: across, length: length)
        case .ended, .cancelled:
            // Passed on, so a view that saw the gesture begin also sees it end.
            let snaps = lock != .across
            return Result(snap: snaps ? .after(Self.momentumWait) : .none)
        case .none:
            return Result()
        }
    }

    private mutating func decideAndMove(along: Double, across: Double, length: Double) -> Result {
        if lock == .undecided, along != 0 || across != 0 {
            lock = abs(along) > abs(across) ? .along : .across
        }
        guard lock == .along else { return Result() }
        return Result(consumes: true, move: -along / length)
    }
}
