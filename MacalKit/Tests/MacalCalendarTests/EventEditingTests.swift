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

private let english = Locale(identifier: "en_US")

private func fields(_ change: (inout EventFields) -> Void = { _ in }) -> EventFields {
    var value = EventFields(
        title: "Review", isAllDay: false, start: date(2026, 12, 10, 9), end: date(2026, 12, 10, 10),
        alerts: [.relative(-900)], calendarID: "work", location: "Room 2", url: "", notes: "")
    change(&value)
    return value
}

// MARK: - Repeat

@Suite struct RepeatChoiceTests {
    @Test func simpleRulesAreTheirMenuItems() {
        #expect(RepeatChoice(nil) == .none)
        #expect(RepeatChoice(EventRepeat(frequency: .daily)) == .daily)
        #expect(RepeatChoice(EventRepeat(frequency: .weekly)) == .weekly)
        #expect(RepeatChoice(EventRepeat(frequency: .monthly)) == .monthly)
        #expect(RepeatChoice(EventRepeat(frequency: .yearly)) == .yearly)
    }

    @Test func anythingElseIsCustom() {
        #expect(RepeatChoice(EventRepeat(frequency: .weekly, interval: 2)) == .custom)
        #expect(RepeatChoice(EventRepeat(frequency: .weekly, days: [.init(weekday: 2)])) == .custom)
        #expect(RepeatChoice(EventRepeat(frequency: .daily, end: .after(3))) == .custom)
        #expect(RepeatChoice(EventRepeat(frequency: .monthly, monthDays: [15])) == .custom)
    }

    @Test func menuItemsGiveTheirRules() {
        #expect(RepeatChoice.none.rule == nil)
        #expect(RepeatChoice.custom.rule == nil)
        #expect(RepeatChoice.monthly.rule == EventRepeat(frequency: .monthly))
    }
}

@Suite struct RepeatDescriptionTests {
    @Test func plainRepeats() {
        #expect(EventRepeat(frequency: .daily).describe(locale: english, timeZone: berlin) == "Every day")
        #expect(EventRepeat(frequency: .weekly, interval: 2).describe(locale: english, timeZone: berlin) == "Every 2 weeks")
    }

    @Test func weekdaysInWeekOrder() {
        let rule = EventRepeat(frequency: .weekly, days: [.init(weekday: 4), .init(weekday: 1), .init(weekday: 2)])
        #expect(rule.describe(locale: english, timeZone: berlin) == "Every week on Monday, Wednesday and Sunday")
    }

    @Test func workdays() {
        let rule = EventRepeat(frequency: .weekly, days: (2...6).map { .init(weekday: $0) })
        #expect(rule.describe(locale: english, timeZone: berlin) == "Every week on weekdays")
    }

    @Test func ordinalDaysAndEnds() {
        let rule = EventRepeat(frequency: .monthly, days: [.init(weekday: 3, ordinal: 2)], end: .after(5))
        #expect(rule.describe(locale: english, timeZone: berlin) == "Every month on the second Tuesday, 5 times")
        let until = EventRepeat(frequency: .daily, end: .on(date(2027, 3, 1, 23, 59, 59)))
        #expect(until.describe(locale: english, timeZone: berlin) == "Every day, until Mar 1, 2027")
    }
}

@Suite struct CustomRepeatTests {
    // Thursday, December 10, 2026.
    private let start = date(2026, 12, 10, 9)

    @Test func newFormIsWeeklyOnTheStartsWeekday() {
        let form = CustomRepeat(rule: nil, start: start, calendar: calendar())
        #expect(form.frequency == .weekly)
        #expect(form.interval == 1)
        #expect(form.weekdays == [5])
        #expect(form.endKind == .never)
    }

    @Test func formReadsAnExistingRule() {
        let rule = EventRepeat(frequency: .weekly, interval: 2, days: [.init(weekday: 2), .init(weekday: 4)], end: .after(6))
        let form = CustomRepeat(rule: rule, start: start, calendar: calendar())
        #expect(form.interval == 2)
        #expect(form.weekdays == [2, 4])
        #expect(form.endKind == .afterCount)
        #expect(form.count == 6)
        #expect(form.rule(start: start, calendar: calendar()) == rule)
    }

    @Test func onlyTheStartsWeekdayMeansAPlainWeeklyRule() {
        var form = CustomRepeat(rule: nil, start: start, calendar: calendar())
        form.interval = 3
        #expect(form.rule(start: start, calendar: calendar()) == EventRepeat(frequency: .weekly, interval: 3))
        form.weekdays = []
        #expect(form.rule(start: start, calendar: calendar()).days.isEmpty)
    }

    @Test func weekdaysOnlyApplyToWeeklyRepeats() {
        var form = CustomRepeat(rule: nil, start: start, calendar: calendar())
        form.weekdays = [2, 3]
        form.frequency = .monthly
        #expect(form.rule(start: start, calendar: calendar()) == EventRepeat(frequency: .monthly))
    }

    @Test func intervalAndCountAreClamped() {
        var form = CustomRepeat(rule: nil, start: start, calendar: calendar())
        form.frequency = .daily
        form.interval = 0
        form.endKind = .afterCount
        form.count = 0
        #expect(form.rule(start: start, calendar: calendar()) == EventRepeat(frequency: .daily, interval: 1, end: .after(1)))
    }

    @Test func endDateIncludesTheWholeLastDay() {
        var form = CustomRepeat(rule: nil, start: start, calendar: calendar())
        form.frequency = .daily
        form.endKind = .onDate
        form.endDate = date(2026, 12, 20, 0)
        #expect(form.rule(start: start, calendar: calendar()).end == .on(date(2026, 12, 20, 23, 59, 59)))
    }

    @Test func endDateIsNeverBeforeTheStart() {
        var form = CustomRepeat(rule: nil, start: start, calendar: calendar())
        form.endKind = .onDate
        form.endDate = date(2026, 12, 1)
        #expect(form.rule(start: start, calendar: calendar()).end == .on(date(2026, 12, 10, 23, 59, 59)))
    }

    @Test func formFitsOnlyRulesItCanShow() {
        #expect(CustomRepeat.fits(EventRepeat(frequency: .weekly, days: [.init(weekday: 2)])))
        #expect(!CustomRepeat.fits(EventRepeat(frequency: .monthly, days: [.init(weekday: 3, ordinal: 2)])))
        #expect(!CustomRepeat.fits(EventRepeat(frequency: .monthly, days: [.init(weekday: 3)])))
        #expect(!CustomRepeat.fits(EventRepeat(frequency: .yearly, months: [3])))
    }
}

// MARK: - Alerts

@Suite struct AlertTests {
    @Test func offsets() {
        #expect(AlertChoice.atTime.offset == 0)
        #expect(AlertChoice.minutes15.offset == -900)
        #expect(AlertChoice.hours2.offset == -7200)
        #expect(AlertChoice.days2.offset == -172_800)
    }

    @Test func labels() {
        #expect(AlertChoice.atTime.label == "At time of event")
        #expect(AlertChoice.minutes5.label == "5 minutes before")
        #expect(AlertChoice.hour1.label == "1 hour before")
        #expect(AlertChoice.day1.label == "1 day before")
        #expect(EventAlerts.label(for: .relative(-20 * 60)) == "20 minutes before")
        #expect(EventAlerts.label(for: .relative(90 * 60)) == "90 minutes after")
    }

    @Test func togglingAddsAndRemovesKeepingOthers() {
        var alerts: [EventAlert] = []
        alerts = EventAlerts.toggling(.day1, in: alerts)
        alerts = EventAlerts.toggling(.minutes15, in: alerts)
        #expect(alerts == [.relative(-900), .relative(-86_400)])
        #expect(EventAlerts.contains(.day1, in: alerts))
        alerts = EventAlerts.toggling(.day1, in: alerts)
        #expect(alerts == [.relative(-900)])
    }

    @Test func summary() {
        #expect(EventAlerts.summary([]) == "None")
        #expect(EventAlerts.summary([.relative(-86_400), .relative(0)]) == "At time of event, 1 day before")
    }
}

// MARK: - Changes

@Suite struct ChangeTests {
    @Test func nothingChanged() {
        #expect(fields().changes(from: fields()).isEmpty)
    }

    @Test func eachPartIsReported() {
        let old = fields()
        #expect(fields { $0.title = "Retro" }.changes(from: old) == [.title])
        #expect(fields { $0.end = date(2026, 12, 10, 11) }.changes(from: old) == [.timing])
        #expect(fields { $0.isAllDay = true }.changes(from: old) == [.timing])
        #expect(fields { $0.repeatRule = EventRepeat(frequency: .daily) }.changes(from: old) == [.repeatRule])
        #expect(fields { $0.alerts = [] }.changes(from: old) == [.alerts])
        #expect(fields { $0.calendarID = "home" }.changes(from: old) == [.calendar])
        #expect(fields { $0.location = "" }.changes(from: old) == [.location])
        #expect(fields { $0.url = "example.com" }.changes(from: old) == [.url])
        #expect(fields { $0.notes = "Agenda" }.changes(from: old) == [.notes])
    }

    @Test func alertOrderDoesNotCount() {
        let old = fields { $0.alerts = [.relative(0), .relative(-900)] }
        #expect(fields { $0.alerts = [.relative(-900), .relative(0)] }.changes(from: old).isEmpty)
    }

    @Test func severalChanges() {
        let changed = fields { $0.title = "Retro"; $0.notes = "Agenda" }
        #expect(changed.changes(from: fields()) == [.title, .notes])
    }
}

@Suite struct SaveRuleTests {
    @Test func singleEventsSaveRightAway() {
        #expect(SaveRule(changes: [.title], isRecurring: false) == .saveNow)
        #expect(SaveRule(changes: [.repeatRule], isRecurring: false) == .saveNow)
    }

    @Test func repeatingEventsAsk() {
        #expect(SaveRule(changes: [.title, .timing], isRecurring: true) == .ask([.thisEvent, .futureEvents]))
    }

    @Test func newRuleOrCalendarOnlyApplyToTheFuture() {
        #expect(SaveRule(changes: [.repeatRule], isRecurring: true) == .ask([.futureEvents]))
        #expect(SaveRule(changes: [.calendar, .notes], isRecurring: true) == .ask([.futureEvents]))
    }

    @Test func noChangeNeedsNoQuestion() {
        #expect(SaveRule(changes: [], isRecurring: true) == .saveNow)
    }
}

// MARK: - Timing edits

@Suite struct TimingEditTests {
    private func timed(_ start: Date, _ end: Date) -> EventTiming { EventTiming(start: start, end: end, isAllDay: false) }
    private func allDay(_ first: Date, _ last: Date) -> EventTiming {
        EventTiming(start: first, end: calendar().date(byAdding: .day, value: 1, to: last)!.addingTimeInterval(-1), isAllDay: true)
    }

    @Test func movingTheStartKeepsTheDuration() {
        let moved = timed(date(2026, 12, 10, 9), date(2026, 12, 10, 10, 30)).movingStart(to: date(2026, 12, 11, 14), calendar: calendar())
        #expect(moved == timed(date(2026, 12, 11, 14), date(2026, 12, 11, 15, 30)))
    }

    @Test func movingAnAllDayStartKeepsTheDays() {
        let moved = allDay(date(2026, 12, 10), date(2026, 12, 12)).movingStart(to: date(2027, 3, 27, 15), calendar: calendar())
        // Across the start of daylight saving time on March 28.
        #expect(moved == allDay(date(2027, 3, 27), date(2027, 3, 29)))
    }

    @Test func endIsNeverBeforeTheStart() {
        let timing = timed(date(2026, 12, 10, 9), date(2026, 12, 10, 10))
        #expect(timing.settingEnd(date(2026, 12, 10, 8), calendar: calendar()) == timed(date(2026, 12, 10, 9), date(2026, 12, 10, 9)))
        #expect(timing.settingEnd(date(2026, 12, 10, 12), calendar: calendar()) == timed(date(2026, 12, 10, 9), date(2026, 12, 10, 12)))
    }

    @Test func allDayEndIsTheChosenDay() {
        let timing = allDay(date(2026, 12, 10), date(2026, 12, 10))
        #expect(timing.settingEnd(date(2026, 12, 13, 0), calendar: calendar()) == allDay(date(2026, 12, 10), date(2026, 12, 13)))
        #expect(timing.settingEnd(date(2026, 12, 9), calendar: calendar()) == allDay(date(2026, 12, 10), date(2026, 12, 10)))
    }

    @Test func switchingAllDayOnCoversTheSameDays() {
        let timing = timed(date(2026, 12, 10, 22), date(2026, 12, 11, 1))
        #expect(timing.settingAllDay(true, calendar: calendar()) == allDay(date(2026, 12, 10), date(2026, 12, 11)))
    }

    @Test func switchingAllDayOffGivesAnHourAtNine() {
        let timing = allDay(date(2026, 12, 10), date(2026, 12, 12))
        #expect(timing.settingAllDay(false, calendar: calendar()) == timed(date(2026, 12, 10, 9), date(2026, 12, 10, 10)))
    }

    @Test func sameSettingChangesNothing() {
        let timing = timed(date(2026, 12, 10, 9), date(2026, 12, 10, 10))
        #expect(timing.settingAllDay(false, calendar: calendar()) == timing)
    }
}

// MARK: - URL

@Suite struct EventURLTests {
    @Test func emptyIsNoURL() {
        #expect(EventURL(parsing: "  ") == .none)
    }

    @Test func schemesStay() {
        #expect(EventURL(parsing: "https://example.com/a") == .url(URL(string: "https://example.com/a")!))
        #expect(EventURL(parsing: "zoommtg://zoom.us/join?confno=1") == .url(URL(string: "zoommtg://zoom.us/join?confno=1")!))
    }

    @Test func barePlacesGetHTTPS() {
        #expect(EventURL(parsing: " example.com/meet ") == .url(URL(string: "https://example.com/meet")!))
        #expect(EventURL(parsing: "example.com:8080/x") == .url(URL(string: "https://example.com:8080/x")!))
    }

    @Test func plainTextIsNotAURL() {
        #expect(EventURL(parsing: "the usual room") == .invalid)
        #expect(EventURL(parsing: "nothing") == .invalid)
        #expect(EventURL(parsing: "localhost:8080") == .invalid)
    }
}
