import Foundation
import Testing
@testable import MacalCalendar

// MARK: - Helpers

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

// MARK: - Duplicate

@Suite struct DuplicateTests {
    @Test func timedEventGoesRightAfterTheOriginal() {
        let copy = EventPlacement.duplicate(timed(date(2026, 12, 10, 9), date(2026, 12, 10, 10, 30)), calendar: calendar())
        #expect(copy == timed(date(2026, 12, 10, 10, 30), date(2026, 12, 10, 12)))
    }

    @Test func timedEventNearMidnightStaysOnTheSameDay() {
        let copy = EventPlacement.duplicate(timed(date(2026, 12, 10, 22), date(2026, 12, 10, 23, 30)), calendar: calendar())
        #expect(copy == timed(date(2026, 12, 10, 22, 30), date(2026, 12, 11)))
    }

    @Test func eventEndingAtMidnightIsCopiedInPlace() {
        let copy = EventPlacement.duplicate(timed(date(2026, 12, 10, 23), date(2026, 12, 11)), calendar: calendar())
        #expect(copy == timed(date(2026, 12, 10, 23), date(2026, 12, 11)))
    }

    @Test func eventCrossingMidnightGoesRightAfter() {
        let copy = EventPlacement.duplicate(timed(date(2026, 12, 10, 22), date(2026, 12, 11, 2)), calendar: calendar())
        #expect(copy == timed(date(2026, 12, 11, 2), date(2026, 12, 11, 6)))
    }

    @Test func allDayEventKeepsItsDays() {
        // EventKit reports a one-day all-day event as ending at 23:59:59.
        let original = EventTiming(start: date(2026, 12, 10), end: date(2026, 12, 10, 23, 59, 59), isAllDay: true)
        let copy = EventPlacement.duplicate(original, calendar: calendar())
        #expect(copy == EventTiming(start: date(2026, 12, 10), end: date(2026, 12, 10), isAllDay: true))
    }

    @Test func multiDayAllDayEventEndingAtMidnight() {
        let original = EventTiming(start: date(2026, 12, 10), end: date(2026, 12, 13), isAllDay: true)
        let copy = EventPlacement.duplicate(original, calendar: calendar())
        #expect(copy == EventTiming(start: date(2026, 12, 10), end: date(2026, 12, 12), isAllDay: true))
    }
}

// MARK: - Paste

@Suite struct PasteTests {
    @Test func timedEventAtAChosenTime() {
        let original = timed(date(2026, 12, 10, 9), date(2026, 12, 10, 10, 30))
        let pasted = EventPlacement.paste(original, onDay: date(2026, 12, 14, 15), at: 14 * 3600, calendar: calendar())
        #expect(pasted == timed(date(2026, 12, 14, 14), date(2026, 12, 14, 15, 30)))
    }

    @Test func timedEventKeepsItsTimeOfDayWithoutATime() {
        let original = timed(date(2026, 12, 10, 9, 15), date(2026, 12, 10, 10))
        let pasted = EventPlacement.paste(original, onDay: date(2026, 12, 3), at: nil, calendar: calendar())
        #expect(pasted == timed(date(2026, 12, 3, 9, 15), date(2026, 12, 3, 10)))
    }

    @Test func timedEventKeepsItsWallClockTimeAcrossDaylightSaving() {
        // Pasted from winter time into summer time.
        let original = timed(date(2026, 3, 20, 9), date(2026, 3, 20, 10))
        let pasted = EventPlacement.paste(original, onDay: date(2026, 4, 2), at: nil, calendar: calendar())
        #expect(pasted == timed(date(2026, 4, 2, 9), date(2026, 4, 2, 10)))
    }

    @Test func allDayEventKeepsItsLength() {
        let original = EventTiming(start: date(2026, 12, 10), end: date(2026, 12, 12, 23, 59, 59), isAllDay: true)
        let pasted = EventPlacement.paste(original, onDay: date(2026, 12, 20, 11), at: 9 * 3600, calendar: calendar())
        #expect(pasted == EventTiming(start: date(2026, 12, 20), end: date(2026, 12, 22), isAllDay: true))
    }

    @Test func pasteDayPrefersTheSelectedDay() {
        let day = EventPlacement.pasteDay(
            selectedDay: date(2026, 12, 9, 13),
            today: date(2026, 12, 10, 8),
            visible: DateInterval(start: date(2026, 12, 7), end: date(2026, 12, 14)),
            shownDay: date(2026, 12, 7),
            calendar: calendar()
        )
        #expect(day == date(2026, 12, 9))
    }

    @Test func pasteDayIsTodayWhenVisible() {
        let day = EventPlacement.pasteDay(
            selectedDay: nil,
            today: date(2026, 12, 10, 8),
            visible: DateInterval(start: date(2026, 12, 7), end: date(2026, 12, 14)),
            shownDay: date(2026, 12, 7),
            calendar: calendar()
        )
        #expect(day == date(2026, 12, 10))
    }

    @Test func pasteDayIsTheShownDayOtherwise() {
        let day = EventPlacement.pasteDay(
            selectedDay: nil,
            today: date(2026, 12, 10, 8),
            visible: DateInterval(start: date(2027, 1, 4), end: date(2027, 1, 11)),
            shownDay: date(2027, 1, 4),
            calendar: calendar()
        )
        #expect(day == date(2027, 1, 4))
    }
}

// MARK: - Clipboard

@Suite struct EventClipboardTests {
    @Test func emptyClipboardPastesNothing() {
        let clipboard = EventClipboard<Int>()
        #expect(clipboard.item(forPasteboardText: "Standup") == nil)
        #expect(clipboard.item(forPasteboardText: nil) == nil)
    }

    @Test func pastesWhileThePasteboardIsUnchanged() {
        var clipboard = EventClipboard<Int>()
        clipboard.store(1, text: "Standup\nThursday")
        #expect(clipboard.item(forPasteboardText: "Standup\nThursday") == 1)
        // Pasting does not use it up.
        #expect(clipboard.item(forPasteboardText: "Standup\nThursday") == 1)
    }

    @Test func somethingElseCopiedReplacesIt() {
        var clipboard = EventClipboard<Int>()
        clipboard.store(1, text: "Standup\nThursday")
        #expect(clipboard.item(forPasteboardText: "some other text") == nil)
        #expect(clipboard.item(forPasteboardText: nil) == nil)
    }

    @Test func aNewCopyReplacesTheOldOne() {
        var clipboard = EventClipboard<Int>()
        clipboard.store(1, text: "Standup")
        clipboard.store(2, text: "Review")
        #expect(clipboard.item(forPasteboardText: "Review") == 2)
        #expect(clipboard.item(forPasteboardText: "Standup") == nil)
    }
}

// MARK: - Plain text

@Suite struct EventTextTests {
    private let locale = Locale(identifier: "en_US")

    @Test func timedEventOnOneDay() {
        let text = EventText.describe(
            title: "Design review",
            timing: timed(date(2026, 12, 10, 9), date(2026, 12, 10, 10, 30)),
            location: "Room 4",
            calendarTitle: "Work",
            calendar: calendar(),
            locale: locale
        )
        let lines = text.split(separator: "\n").map(String.init)
        #expect(lines.count == 4)
        #expect(lines[0] == "Design review")
        #expect(lines[1].hasPrefix("Thursday, December 10, 2026, 9:00"))
        #expect(lines[1].hasSuffix("10:30\u{202F}AM"))
        #expect(lines[2] == "Room 4")
        #expect(lines[3] == "Calendar: Work")
    }

    @Test func allDayEventWithoutLocation() {
        let text = EventText.describe(
            title: "Holiday",
            timing: EventTiming(start: date(2026, 12, 24), end: date(2026, 12, 24, 23, 59, 59), isAllDay: true),
            location: nil,
            calendarTitle: nil,
            calendar: calendar(),
            locale: locale
        )
        #expect(text == "Holiday\nThursday, December 24, 2026, all day")
    }

    @Test func multiDayAllDayEvent() {
        let text = EventText.describe(
            title: "Trip",
            timing: EventTiming(start: date(2026, 12, 24), end: date(2026, 12, 27), isAllDay: true),
            location: nil,
            calendarTitle: nil,
            calendar: calendar(),
            locale: locale
        )
        #expect(text == "Trip\nThursday, December 24, 2026 to Saturday, December 26, 2026, all day")
    }
}
