import Foundation
import Testing
@testable import MacalCalendar

private let berlin = TimeZone(identifier: "Europe/Berlin")!

private func calendar() -> Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = berlin
    calendar.firstWeekday = 2
    return calendar
}

private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 0, _ minute: Int = 0, _ second: Int = 0) -> Date {
    calendar().date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second))!
}

private func timed(_ start: Date, _ end: Date) -> EventTiming {
    EventTiming(start: start, end: end, isAllDay: false)
}

/// An all-day event over `first` through `last`, ending on the last second like EventKit reports it.
private func allDay(_ first: Date, through last: Date) -> EventTiming {
    EventTiming(start: first, end: calendar().date(byAdding: .day, value: 1, to: last)!.addingTimeInterval(-1), isAllDay: true)
}

private func move(_ timing: EventTiming, _ grab: EventMove.Grab, _ place: EventMove.Place) -> EventTiming {
    EventMove.timing(timing, grabbed: grab, droppedAt: place, calendar: calendar())
}

@Suite struct EventMoveHourGridTests {
    @Test func timedEventMovesToAnotherDayAndTime() {
        let event = timed(date(2026, 12, 10, 9), date(2026, 12, 10, 10, 30))
        let moved = move(event, .piece(start: event.start), .time(date(2026, 12, 12, 14, 15)))
        #expect(moved == timed(date(2026, 12, 12, 14, 15), date(2026, 12, 12, 15, 45)))
    }

    @Test func laterPieceOfAnEventCrossingMidnightMovesTheWholeEvent() {
        // 22:00 to 02:00; the piece on the 11th starts at midnight. Dragged down one hour and
        // one day to the right.
        let event = timed(date(2026, 12, 10, 22), date(2026, 12, 11, 2))
        let moved = move(event, .piece(start: date(2026, 12, 11)), .time(date(2026, 12, 12, 1)))
        #expect(moved == timed(date(2026, 12, 11, 23), date(2026, 12, 12, 3)))
    }

    @Test func movingAcrossTheDaylightSavingChangeKeepsTheClockTimeAndDuration() {
        // Berlin leaves summer time on October 25, 2026.
        let event = timed(date(2026, 10, 24, 9), date(2026, 10, 24, 10))
        let moved = move(event, .piece(start: event.start), .time(date(2026, 10, 26, 9)))
        #expect(moved == timed(date(2026, 10, 26, 9), date(2026, 10, 26, 10)))
    }

    @Test func allDayEventDroppedInTheGridBecomesOneHour() {
        let event = allDay(date(2026, 12, 10), through: date(2026, 12, 12))
        let moved = move(event, .day(date(2026, 12, 11)), .time(date(2026, 12, 14, 15)))
        #expect(moved == timed(date(2026, 12, 14, 15), date(2026, 12, 14, 16)))
    }

    @Test func dayLongTimedEventDroppedInTheGridKeepsItsDuration() {
        let event = timed(date(2026, 12, 10, 12), date(2026, 12, 12, 12))
        let moved = move(event, .day(date(2026, 12, 10)), .time(date(2026, 12, 14, 8)))
        #expect(moved == timed(date(2026, 12, 14, 8), date(2026, 12, 16, 8)))
    }
}

@Suite struct EventMoveAllDayRowTests {
    @Test func timedEventBecomesAllDayOnTheDropDay() {
        let event = timed(date(2026, 12, 10, 9), date(2026, 12, 10, 10))
        let moved = move(event, .piece(start: event.start), .allDayRow(date(2026, 12, 13)))
        #expect(moved == allDay(date(2026, 12, 13), through: date(2026, 12, 13)))
    }

    @Test func multiDayBarKeepsItsNumberOfDays() {
        // Three days, grabbed on its middle day and dropped two days later.
        let event = allDay(date(2026, 12, 10), through: date(2026, 12, 12))
        let moved = move(event, .day(date(2026, 12, 11)), .allDayRow(date(2026, 12, 13)))
        #expect(moved == allDay(date(2026, 12, 12), through: date(2026, 12, 14)))
    }

    @Test func barEndingAtMidnightKeepsItsNumberOfDays() {
        // EventKit may also report the end as the next midnight.
        let event = EventTiming(start: date(2026, 12, 10), end: date(2026, 12, 12), isAllDay: true)
        let moved = move(event, .day(date(2026, 12, 10)), .allDayRow(date(2026, 12, 7)))
        #expect(moved == allDay(date(2026, 12, 7), through: date(2026, 12, 8)))
    }

    @Test func dayLongTimedBarMovesByDaysKeepingItsTimes() {
        let event = timed(date(2026, 12, 10, 12), date(2026, 12, 12, 12))
        let moved = move(event, .day(date(2026, 12, 10)), .allDayRow(date(2026, 12, 11)))
        #expect(moved == timed(date(2026, 12, 11, 12), date(2026, 12, 13, 12)))
    }
}

@Suite struct EventMoveMonthTests {
    @Test func timedEventKeepsTimeOfDayAndDuration() {
        let event = timed(date(2026, 12, 10, 9, 30), date(2026, 12, 10, 11))
        let moved = move(event, .day(date(2026, 12, 10)), .day(date(2026, 12, 24)))
        #expect(moved == timed(date(2026, 12, 24, 9, 30), date(2026, 12, 24, 11)))
    }

    @Test func allDayEventKeepsItsNumberOfDays() {
        let event = allDay(date(2026, 12, 10), through: date(2026, 12, 11))
        let moved = move(event, .day(date(2026, 12, 11)), .day(date(2026, 12, 1)))
        #expect(moved == allDay(date(2026, 11, 30), through: date(2026, 12, 1)))
    }

    @Test func eventCrossingMidnightGrabbedOnItsSecondDay() {
        let event = timed(date(2026, 12, 10, 22), date(2026, 12, 11, 2))
        let moved = move(event, .day(date(2026, 12, 11)), .day(date(2026, 12, 15)))
        #expect(moved == timed(date(2026, 12, 14, 22), date(2026, 12, 15, 2)))
    }

    @Test func movingOverTheDaylightSavingChangeKeepsTheClockTime() {
        let event = timed(date(2026, 3, 27, 9), date(2026, 3, 27, 10))
        let moved = move(event, .day(date(2026, 3, 27)), .day(date(2026, 3, 30)))
        #expect(moved == timed(date(2026, 3, 30, 9), date(2026, 3, 30, 10)))
    }
}

@Suite struct EventMoveUnchangedTests {
    @Test func sameDaysWrittenEitherWayAreUnchanged() {
        let old = EventTiming(start: date(2026, 12, 10), end: date(2026, 12, 11), isAllDay: true)
        let new = move(old, .day(date(2026, 12, 10)), .day(date(2026, 12, 10)))
        #expect(EventMove.isUnchanged(new, from: old, calendar: calendar()))
    }

    @Test func otherTimeOrKindIsAChange() {
        let old = timed(date(2026, 12, 10, 9), date(2026, 12, 10, 10))
        #expect(!EventMove.isUnchanged(timed(date(2026, 12, 10, 9, 15), date(2026, 12, 10, 10, 15)), from: old, calendar: calendar()))
        #expect(!EventMove.isUnchanged(allDay(date(2026, 12, 10), through: date(2026, 12, 10)), from: old, calendar: calendar()))
    }
}

@Suite struct EventMoveGeometryTests {
    @Test func columnsClampToTheGrid() {
        #expect(EventMove.column(atX: -20, columnWidth: 100, count: 7) == 0)
        #expect(EventMove.column(atX: 250, columnWidth: 100, count: 7) == 2)
        #expect(EventMove.column(atX: 900, columnWidth: 100, count: 7) == 6)
    }

    @Test func monthCellsAreRowMajor() {
        #expect(EventMove.cell(atX: 150, y: 250, cellWidth: 100, cellHeight: 100, columns: 7, rows: 6) == 15)
        #expect(EventMove.cell(atX: 9_999, y: 9_999, cellWidth: 100, cellHeight: 100, columns: 7, rows: 6) == 41)
    }

    @Test func pieceSnapsToFifteenMinutes() {
        #expect(EventMove.pieceStartMinute(from: 540, movedBy: 37, length: 60, isWholeEvent: true) == 570)
        #expect(EventMove.pieceStartMinute(from: 540, movedBy: 38, length: 60, isWholeEvent: true) == 585)
    }

    @Test func wholeEventStaysOnItsDay() {
        #expect(EventMove.pieceStartMinute(from: 1320, movedBy: 120, length: 90, isWholeEvent: true) == 1350)
        #expect(EventMove.pieceStartMinute(from: 60, movedBy: -200, length: 90, isWholeEvent: true) == 0)
    }

    @Test func pieceOfALongerEventOnlyKeepsItsTopOnTheDay() {
        #expect(EventMove.pieceStartMinute(from: 1320, movedBy: 300, length: 120, isWholeEvent: false) == 1425)
    }

    @Test func dropFromTheAllDayRowRoundsDownAndFits() {
        #expect(EventMove.dropStartMinute(atMinute: 612) == 600)
        #expect(EventMove.dropStartMinute(atMinute: 1430) == 1380)
        #expect(EventMove.dropStartMinute(atMinute: -5) == 0)
    }
}
