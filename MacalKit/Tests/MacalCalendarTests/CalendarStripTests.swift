import Foundation
import Testing
@testable import MacalCalendar

private func calendar(firstWeekday: Int = 2) -> Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "Europe/Berlin")!
    calendar.firstWeekday = firstWeekday
    return calendar
}

private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 0) -> Date {
    calendar().date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
}

@Suite struct CalendarStripIndexTests {
    let strip = CalendarStrip(calendar: calendar())

    @Test func originIsAWeekStart() {
        #expect(strip.origin == date(2001, 1, 1))
        let sunday = CalendarStrip(calendar: calendar(firstWeekday: 1))
        #expect(sunday.origin == date(2000, 12, 31))
    }

    @Test func dayIndexRoundTripsAcrossDaylightSavingAndFarDates() {
        for day in [date(2026, 3, 29, 15), date(2026, 10, 25, 23), date(1950, 6, 1, 8), date(2400, 2, 29, 12)] {
            let index = strip.dayIndex(of: day)
            #expect(strip.day(index) == calendar().startOfDay(for: day))
        }
        #expect(strip.dayIndex(of: date(2000, 12, 31)) == -1)
    }

    @Test func weekIndexFloorsForDaysBeforeTheOrigin() {
        #expect(strip.weekIndex(of: date(2001, 1, 7)) == 0)
        #expect(strip.weekIndex(of: date(2001, 1, 8)) == 1)
        #expect(strip.weekIndex(of: date(2000, 12, 31)) == -1)
        #expect(strip.weekIndex(of: date(2000, 12, 25)) == -1)
        #expect(strip.weekIndex(of: date(2000, 12, 24)) == -2)
        #expect(strip.weekStart(strip.weekIndex(of: date(2026, 12, 9))) == date(2026, 12, 7))
    }

    @Test func monthTopWeekIsTheWeekOfTheFirst() {
        // December 1, 2026 is a Tuesday; its week starts Monday, November 30.
        #expect(strip.weekStart(strip.monthTopWeek(for: date(2026, 12, 20))) == date(2026, 11, 30))
    }
}

@Suite struct FocusMonthTests {
    let strip = CalendarStrip(calendar: calendar())

    @Test func monthGridAtRestFocusesItsMonth() {
        for month in 1...12 {
            let first = date(2027, month, 1)
            let top = Double(strip.monthTopWeek(for: first))
            #expect(strip.focusMonth(topWeek: top, visibleWeeks: 6) == first)
        }
    }

    @Test func focusFollowsTheMonthFillingMostOfTheView() {
        let top = Double(strip.monthTopWeek(for: date(2026, 12, 1)))
        // One row down (Dec 7 … Jan 17) December has 25 days; two rows down (Dec 14 … Jan 24)
        // January has 24 against December's 18.
        #expect(strip.focusMonth(topWeek: top + 1, visibleWeeks: 6) == date(2026, 12, 1))
        #expect(strip.focusMonth(topWeek: top + 2, visibleWeeks: 6) == date(2027, 1, 1))
    }

    @Test func partlyVisibleRowsCountByTheirVisiblePart() {
        // 1.5 rows down: half of the Dec 7 row, full rows from Dec 14 to Jan 11, half of the
        // Jan 18 row: December 21.5 days' worth, January 20.5. At 1.75 January wins.
        let top = Double(strip.monthTopWeek(for: date(2026, 12, 1)))
        #expect(strip.focusMonth(topWeek: top + 1.5, visibleWeeks: 6) == date(2026, 12, 1))
        #expect(strip.focusMonth(topWeek: top + 1.75, visibleWeeks: 6) == date(2027, 1, 1))
    }
}

@Suite struct StripScrollTests {
    @Test func visibleUnitsIncludePartlyShownOnes() {
        #expect(StripScroll.visible(10, count: 7) == 10..<17)
        #expect(StripScroll.visible(10.25, count: 7) == 10..<18)
        #expect(StripScroll.visible(-3.5, count: 1) == -4..<(-2))
    }

    @Test func unitUnderAPointIsClampedToTheView() {
        #expect(StripScroll.unit(at: 0, position: 10.5, unitLength: 100, count: 7) == 10)
        #expect(StripScroll.unit(at: 60, position: 10.5, unitLength: 100, count: 7) == 11)
        #expect(StripScroll.unit(at: -20, position: 10.5, unitLength: 100, count: 7) == 10)
        #expect(StripScroll.unit(at: 5000, position: 10.5, unitLength: 100, count: 7) == 17)
        #expect(StripScroll.unit(at: 250, position: -2, unitLength: 100, count: 6) == 0)
    }

    @Test func alignedStepsLandOnPeriodStarts() {
        #expect(StripScroll.alignedStep(from: 14, by: 1, period: 7) == 21)
        #expect(StripScroll.alignedStep(from: 14, by: -1, period: 7) == 7)
        #expect(StripScroll.alignedStep(from: 10, by: 1, period: 7) == 14)
        #expect(StripScroll.alignedStep(from: 10, by: -1, period: 7) == 7)
        #expect(StripScroll.alignedStep(from: -3, by: 1, period: 7) == 0)
        #expect(StripScroll.alignedStep(from: -3, by: -1, period: 7) == -7)
        #expect(StripScroll.alignedStep(from: -7, by: -1, period: 7) == -14)
        #expect(StripScroll.alignedStep(from: 5, by: 1, period: 1) == 6)
    }

    @Test func longJumpsAnimateOnlyTheirLastPart() {
        #expect(StripScroll.animationStart(from: 0, to: 5, maxDistance: 14) == 0)
        #expect(StripScroll.animationStart(from: 0, to: 700, maxDistance: 14) == 686)
        #expect(StripScroll.animationStart(from: 700, to: 0, maxDistance: 14) == 14)
    }

    @Test func wheelNotchesMoveOneToThreeUnits() {
        #expect(StripScroll.wheelSteps(1) == -1)
        #expect(StripScroll.wheelSteps(-0.1) == 1)
        #expect(StripScroll.wheelSteps(-9) == 3)
        #expect(StripScroll.wheelSteps(0) == 0)
    }
}

@Suite struct LoadWindowTests {
    @Test func loadsAroundTheVisibleDays() {
        #expect(CalendarLoadWindow.days(loaded: nil, visible: 100..<107, padding: 21, margin: 7) == 79..<128)
    }

    @Test func keepsTheWindowWhileEnoughIsLoadedOnBothSides() {
        let loaded = 79..<128
        #expect(CalendarLoadWindow.days(loaded: loaded, visible: 110..<117, padding: 21, margin: 7) == loaded)
        #expect(CalendarLoadWindow.days(loaded: loaded, visible: 86..<93, padding: 21, margin: 7) == loaded)
    }

    @Test func reloadsBeforeTheVisibleDaysReachTheEdge() {
        let loaded = 79..<128
        #expect(CalendarLoadWindow.days(loaded: loaded, visible: 115..<122, padding: 21, margin: 7) == 94..<143)
        #expect(CalendarLoadWindow.days(loaded: loaded, visible: 85..<92, padding: 21, margin: 7) == 64..<113)
    }
}

@Suite struct ScrollRevealTests {
    @Test func nothingToDoWhenInView() {
        #expect(ScrollReveal.offset(showing: 500, to: 548, from: 400, visibleHeight: 300, margin: 24, maxOffset: 800) == nil)
    }

    @Test func scrollsUpToShowSomethingAbove() {
        #expect(ScrollReveal.offset(showing: 100, to: 148, from: 400, visibleHeight: 300, margin: 24, maxOffset: 800) == 76)
    }

    @Test func scrollsDownToShowSomethingBelow() {
        #expect(ScrollReveal.offset(showing: 900, to: 948, from: 400, visibleHeight: 300, margin: 24, maxOffset: 800) == 672)
    }

    @Test func clampsToTheContent() {
        #expect(ScrollReveal.offset(showing: 1100, to: 1152, from: 0, visibleHeight: 300, margin: 24, maxOffset: 852) == 852)
        #expect(ScrollReveal.offset(showing: 0, to: 48, from: 300, visibleHeight: 300, margin: 24, maxOffset: 852) == 0)
    }

    @Test func tallTargetsShowFromTheirTop() {
        #expect(ScrollReveal.offset(showing: 600, to: 1000, from: 0, visibleHeight: 300, margin: 24, maxOffset: 900) == 576)
    }
}

@Suite struct StripScrollTrackerTests {
    private func event(
        _ dx: Double, _ dy: Double, phase: StripScrollTracker.Phase = .none,
        momentum: StripScrollTracker.Phase = .none, precise: Bool = true, inside: Bool = true
    ) -> StripScrollTracker.Event {
        .init(deltaX: dx, deltaY: dy, isPrecise: precise, phase: phase, momentumPhase: momentum, isInside: inside)
    }

    @Test func horizontalSwipeMovesTheStripWithMomentumThenSnaps() {
        var tracker = StripScrollTracker()
        #expect(tracker.handle(event(0, 0, phase: .mayBegin), axis: .horizontal, unitLength: 100) == .init())
        #expect(tracker.handle(event(-30, 2, phase: .began), axis: .horizontal, unitLength: 100) == .init(consumes: true, move: 0.3))
        #expect(tracker.handle(event(-50, 10, phase: .changed), axis: .horizontal, unitLength: 100) == .init(consumes: true, move: 0.5))
        #expect(tracker.handle(event(0, 0, phase: .ended), axis: .horizontal, unitLength: 100)
            == .init(snap: .after(StripScrollTracker.momentumWait)))
        #expect(tracker.handle(event(-20, 0, momentum: .began), axis: .horizontal, unitLength: 100) == .init(consumes: true, move: 0.2))
        #expect(tracker.handle(event(10, 0, momentum: .changed), axis: .horizontal, unitLength: 100) == .init(consumes: true, move: -0.1))
        #expect(tracker.handle(event(0, 0, momentum: .ended), axis: .horizontal, unitLength: 100) == .init(consumes: true, snap: .now))
    }

    @Test func verticalSwipeOverTheHourGridIsLeftAlone() {
        var tracker = StripScrollTracker()
        #expect(tracker.handle(event(1, -20, phase: .began), axis: .horizontal, unitLength: 100) == .init())
        #expect(tracker.handle(event(-40, -5, phase: .changed), axis: .horizontal, unitLength: 100) == .init())
        #expect(tracker.handle(event(0, 0, phase: .ended), axis: .horizontal, unitLength: 100) == .init())
        #expect(tracker.handle(event(0, -30, momentum: .began), axis: .horizontal, unitLength: 100) == .init())
        #expect(tracker.handle(event(0, 0, momentum: .ended), axis: .horizontal, unitLength: 100) == .init())
    }

    @Test func axisIsDecidedByTheFirstMovement() {
        var tracker = StripScrollTracker()
        #expect(tracker.handle(event(0, 0, phase: .began), axis: .vertical, unitLength: 120) == .init())
        #expect(tracker.handle(event(0, 60, phase: .changed), axis: .vertical, unitLength: 120) == .init(consumes: true, move: -0.5))
        // Later sideways movement does not unlock it.
        #expect(tracker.handle(event(80, 0, phase: .changed), axis: .vertical, unitLength: 120) == .init(consumes: true, move: 0))
    }

    @Test func gesturesStartingOutsideAreIgnored() {
        var tracker = StripScrollTracker()
        #expect(tracker.handle(event(-30, 0, phase: .began, inside: false), axis: .horizontal, unitLength: 100) == .init())
        #expect(tracker.handle(event(-30, 0, phase: .changed), axis: .horizontal, unitLength: 100) == .init())
        #expect(tracker.handle(event(-30, 0, momentum: .changed), axis: .horizontal, unitLength: 100) == .init())
    }

    @Test func momentumContinuesOutsideTheView() {
        var tracker = StripScrollTracker()
        _ = tracker.handle(event(0, -40, phase: .began), axis: .vertical, unitLength: 100)
        _ = tracker.handle(event(0, 0, phase: .ended, inside: false), axis: .vertical, unitLength: 100)
        #expect(tracker.handle(event(0, -40, momentum: .changed, inside: false), axis: .vertical, unitLength: 100)
            == .init(consumes: true, move: 0.4))
    }

    @Test func mouseWheelStepsWholeUnits() {
        var tracker = StripScrollTracker()
        #expect(tracker.handle(event(0, -1, precise: false), axis: .vertical, unitLength: 100) == .init(consumes: true, step: 1))
        #expect(tracker.handle(event(0, 2, precise: false), axis: .vertical, unitLength: 100) == .init(consumes: true, step: -2))
        // A plain wheel over the week view scrolls the hours; shift-wheel moves the days.
        #expect(tracker.handle(event(0, -1, precise: false), axis: .horizontal, unitLength: 100) == .init())
        #expect(tracker.handle(event(-1, 0, precise: false), axis: .horizontal, unitLength: 100) == .init(consumes: true, step: 1))
        #expect(tracker.handle(event(0, -1, precise: false, inside: false), axis: .vertical, unitLength: 100) == .init())
    }

    @Test func phaselessPreciseScrollSnapsAfterAPause() {
        var tracker = StripScrollTracker()
        #expect(tracker.handle(event(0, -25, precise: true), axis: .vertical, unitLength: 100)
            == .init(consumes: true, move: 0.25, snap: .after(StripScrollTracker.pauseWait)))
    }
}
