import Foundation
import Testing
@testable import MacalAvailability

// MARK: - Helpers

private let berlin = TimeZone(identifier: "Europe/Berlin")!

/// Gregorian, weeks starting on Monday, in `zone`.
private func calendar(_ zone: TimeZone = berlin) -> Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = zone
    calendar.firstWeekday = 2
    return calendar
}

private func date(
    _ year: Int, _ month: Int, _ day: Int, _ hour: Int = 0, _ minute: Int = 0, in zone: TimeZone = berlin
) -> Date {
    calendar(zone).date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
}

/// Wall-clock hour and minute of `date` in `zone`.
private func clock(_ date: Date, in zone: TimeZone = berlin) -> String {
    let parts = calendar(zone).dateComponents([.hour, .minute], from: date)
    return String(format: "%d:%02d", parts.hour!, parts.minute!)
}

/// Index of the grid row starting at `hour:minute` with the standard 9:00 start and 30-minute slots.
private func row(_ hour: Int, _ minute: Int = 0) -> Int { (hour * 60 + minute - 9 * 60) / 30 }

// MARK: - Busy time

@Suite struct BusyIntervalTests {
    @Test func mergesOverlappingAndTouchingEvents() {
        let events = [
            BusyEvent(start: date(2026, 12, 10, 11), end: date(2026, 12, 10, 12)),
            BusyEvent(start: date(2026, 12, 10, 9), end: date(2026, 12, 10, 10)),
            BusyEvent(start: date(2026, 12, 10, 9, 30), end: date(2026, 12, 10, 10, 30)),
            BusyEvent(start: date(2026, 12, 10, 10, 30), end: date(2026, 12, 10, 10, 45)),
            BusyEvent(start: date(2026, 12, 10, 11, 15), end: date(2026, 12, 10, 11, 30)),
        ]
        #expect(FreeSlots.busyIntervals(events) == [
            DateInterval(start: date(2026, 12, 10, 9), end: date(2026, 12, 10, 10, 45)),
            DateInterval(start: date(2026, 12, 10, 11), end: date(2026, 12, 10, 12)),
        ])
    }

    @Test func skipsFreeDeclinedAllDayAndEmptyEvents() {
        let events = [
            BusyEvent(start: date(2026, 12, 10, 9), end: date(2026, 12, 10, 10), isFree: true),
            BusyEvent(start: date(2026, 12, 10, 10), end: date(2026, 12, 10, 11), isDeclined: true),
            BusyEvent(start: date(2026, 12, 10), end: date(2026, 12, 11), isAllDay: true),
            BusyEvent(start: date(2026, 12, 10, 12), end: date(2026, 12, 10, 12)),
            BusyEvent(start: date(2026, 12, 10, 14), end: date(2026, 12, 10, 15)),
        ]
        #expect(FreeSlots.busyIntervals(events) == [DateInterval(start: date(2026, 12, 10, 14), end: date(2026, 12, 10, 15))])
    }
}

// MARK: - Grid

@Suite struct FreeSlotGridTests {
    @Test func rowsLieWithinWorkingHours() {
        #expect(FreeSlots.rowMinutes(.standard) == Array(stride(from: 540, through: 1050, by: 30)))
        var settings = AvailabilitySettings.standard
        settings.slotMinutes = 90
        #expect(FreeSlots.rowMinutes(settings) == [540, 630, 720, 810, 900, 990])
        settings.slotMinutes = 60
        settings.dayEndMinutes = 17 * 60 + 30
        #expect(FreeSlots.rowMinutes(settings).last == 16 * 60)
        settings.dayEndMinutes = settings.dayStartMinutes
        #expect(FreeSlots.rowMinutes(settings).isEmpty)
    }

    @Test func thisWeekAndNextWithWorkdaysOnly() {
        let now = date(2026, 12, 9, 11, 10)  // Wednesday
        let grid = FreeSlots.grid(settings: .standard, events: [], now: now, calendar: calendar())
        #expect(grid.weeks.count == 2)
        #expect(grid.weeks.map(\.count) == [5, 5])
        #expect(grid.days.first?.date == date(2026, 12, 7))
        #expect(grid.days.last?.date == date(2026, 12, 18))
        #expect(grid.days.allSatisfy { $0.slots.count == 18 })
        #expect(grid.hasFreeSlot)

        let interval = FreeSlots.queryInterval(now: now, weeks: 2, calendar: calendar())
        #expect(interval == DateInterval(start: date(2026, 12, 7), end: date(2026, 12, 21)))
    }

    @Test func pastTimeIsNotOffered() {
        let now = date(2026, 12, 9, 11, 10)
        let grid = FreeSlots.grid(settings: .standard, events: [], now: now, calendar: calendar())
        let monday = grid.days[0], wednesday = grid.days[2]
        #expect(monday.slots.allSatisfy { $0?.state == .past })
        // The 11:00 slot has started, so it is past; 11:30 is the first one offered.
        #expect(wednesday.slots[row(11)]?.state == .past)
        #expect(wednesday.slots[row(11, 30)]?.state == .free)
        #expect(wednesday.slots[row(11, 30)]?.interval == DateInterval(start: date(2026, 12, 9, 11, 30), duration: 1800))
    }

    @Test func busyTimeBlocksEveryOverlappingSlot() {
        let now = date(2026, 12, 9, 11, 10)
        let events = [
            BusyEvent(start: date(2026, 12, 10, 13, 15), end: date(2026, 12, 10, 14)),
            BusyEvent(start: date(2026, 12, 10, 15), end: date(2026, 12, 10, 16), isFree: true),
            BusyEvent(start: date(2026, 12, 10, 16), end: date(2026, 12, 10, 17), isDeclined: true),
            BusyEvent(start: date(2026, 12, 11), end: date(2026, 12, 12), isAllDay: true),
        ]
        let grid = FreeSlots.grid(settings: .standard, events: events, now: now, calendar: calendar())
        let thursday = grid.days[3], friday = grid.days[4]
        #expect(thursday.slots[row(12, 30)]?.state == .free)
        #expect(thursday.slots[row(13)]?.state == .busy)
        #expect(thursday.slots[row(13, 30)]?.state == .busy)
        #expect(thursday.slots[row(14)]?.state == .free)
        #expect(thursday.slots[row(15)]?.state == .free)
        #expect(thursday.slots[row(16, 30)]?.state == .free)
        #expect(friday.slots.allSatisfy { $0?.state == .free })
    }

    @Test func longerSlotsAreBusyWhenAnyPartIsTaken() {
        var settings = AvailabilitySettings.standard
        settings.slotMinutes = 90
        let events = [BusyEvent(start: date(2026, 12, 10, 11, 45), end: date(2026, 12, 10, 12, 15))]
        let grid = FreeSlots.grid(settings: settings, events: events, now: date(2026, 12, 9, 8), calendar: calendar())
        let thursday = grid.days[3]
        #expect(thursday.slots.map { $0?.state } == [.free, .busy, .busy, .free, .free, .free])
    }

    @Test func theHourSkippedByDaylightSavingTimeHasNoSlot() {
        let settings = AvailabilitySettings(
            dayStartMinutes: 0, dayEndMinutes: 6 * 60, workdays: Set(1...7), slotMinutes: 60)
        // In Berlin, clocks go from 2:00 to 3:00 on Sunday, March 29, 2026.
        let grid = FreeSlots.grid(settings: settings, events: [], now: date(2026, 3, 23), weeks: 1, calendar: calendar())
        #expect(grid.days.count == 7)
        let saturday = grid.days[5], sunday = grid.days[6]
        #expect(sunday.date == date(2026, 3, 29))
        #expect(saturday.slots.allSatisfy { $0 != nil })
        #expect(sunday.slots[2] == nil)
        #expect(sunday.slots.compactMap(\.self).map { clock($0.interval.start) } == ["0:00", "1:00", "3:00", "4:00", "5:00"])
        // The slot before the gap is an hour long in real time and ends at 3:00 summer time.
        #expect(sunday.slots[1].map { clock($0.interval.end) } == "3:00")
    }
}

// MARK: - Merging picked slots

@Suite struct SlotMergerTests {
    @Test func consecutiveSlotsOnOneDayBecomeOneRange() {
        func slot(_ day: Int, _ hour: Int, _ minute: Int) -> DateInterval {
            DateInterval(start: date(2026, 12, day, hour, minute), duration: 1800)
        }
        let picked = [slot(15, 15, 0), slot(15, 14, 0), slot(15, 14, 30), slot(15, 16, 30), slot(16, 9, 0)]
        #expect(SlotMerger.merge(picked, calendar: calendar()) == [
            DateInterval(start: date(2026, 12, 15, 14), end: date(2026, 12, 15, 15, 30)),
            slot(15, 16, 30),
            slot(16, 9, 0),
        ])
    }

    @Test func slotsTouchingAcrossMidnightStaySeparate() {
        let late = DateInterval(start: date(2026, 12, 15, 23, 30), duration: 1800)
        let early = DateInterval(start: date(2026, 12, 16), duration: 1800)
        #expect(SlotMerger.merge([early, late], calendar: calendar()) == [late, early])
    }
}

// MARK: - Lines

@Suite struct AvailabilityFormatterTests {
    private func line(_ locale: String, _ zone: String, _ start: Date, minutes: Int = 60) -> String {
        AvailabilityFormatter(locale: Locale(identifier: locale), timeZone: TimeZone(identifier: zone)!)
            .line(for: DateInterval(start: start, duration: TimeInterval(minutes * 60)))
    }

    @Test func linesUseTheLocaleAndAlwaysNameTheTimeZone() {
        let afternoon = date(2026, 12, 15, 14)
        #expect(line("en_US", "Europe/Berlin", afternoon) == "Tue, Dec 15, 2:00–3:00 PM (CET)")
        #expect(line("en_US", "Europe/Berlin", date(2026, 12, 15, 11, 30)) == "Tue, Dec 15, 11:30 AM–12:30 PM (CET)")
        #expect(line("en_US", "Europe/Berlin", date(2026, 6, 16, 14), minutes: 90) == "Tue, Jun 16, 2:00–3:30 PM (CEST)")
        #expect(line("en_GB", "Europe/Berlin", afternoon) == "Tue 15 Dec, 14:00–15:00 (CET)")
        #expect(line("de_DE", "Europe/Berlin", afternoon) == "Di. 15. Dez., 14:00–15:00 (MEZ)")
        #expect(line("en_US", "America/New_York", afternoon) == "Tue, Dec 15, 8:00–9:00 AM (EST)")
        #expect(line("en_US", "UTC", afternoon) == "Tue, Dec 15, 1:00–2:00 PM (GMT)")
        #expect(line("en_US", "Asia/Tokyo", afternoon) == "Tue, Dec 15, 10:00–11:00 PM (GMT+9)")
    }

    @Test func removingThePeriodLeavesQuotedTextAlone() {
        #expect(AvailabilityFormatter.removingPeriod(from: "h:mm a") == "h:mm")
        #expect(AvailabilityFormatter.removingPeriod(from: "a h:mm") == "h:mm")
        #expect(AvailabilityFormatter.removingPeriod(from: "H:mm 'a'") == nil)
        #expect(AvailabilityFormatter.removingPeriod(from: "HH:mm") == nil)
    }
}

// MARK: - Date detection

@Suite struct DateDetectionTests {
    private let local = TimeZone.current

    @Test func findsDatesTimesAndDurations() {
        let text = "Can we talk on December 15, 2026 at 2:00 PM? Otherwise Dec 16, 2026, 2:00–3:30 PM or December 17, 2026."
        let dates = DateDetection.dates(in: text)
        #expect(dates.count == 3)
        #expect(dates.map(\.date) == [
            date(2026, 12, 15, 14, in: local), date(2026, 12, 16, 14, in: local), dates[2].date,
        ])
        #expect(dates.map(\.duration) == [0, 5400, 0])
        #expect(dates.map(\.hasTime) == [true, true, false])
        #expect((text as NSString).substring(with: dates[1].range) == "Dec 16, 2026, 2:00–3:30 PM")
        #expect(calendar(local).isDate(dates[2].date, inSameDayAs: date(2026, 12, 17, in: local)))
    }

    @Test func aTimeZoneInTheTextWins() {
        let dates = DateDetection.dates(in: "Tue, Dec 15, 2026, 8:00–9:00 AM (EST)")
        #expect(dates.first?.date == date(2026, 12, 15, 13, in: TimeZone(identifier: "UTC")!))
        #expect(dates.first?.duration == 3600)
    }

    @Test func recognizesSpokenTimes() {
        #expect(DateDetection.mentionsTime("tomorrow at 3"))
        #expect(DateDetection.mentionsTime("15.12. um 14 Uhr"))
        #expect(DateDetection.mentionsTime("Friday 3pm"))
        #expect(!DateDetection.mentionsTime("December 15, 2026"))
    }

    @Test func datesInsideLinksAreNotReported() {
        let text = "Agenda: https://example.com/2026-12-15/notes and the call on Dec 16, 2026 at 4 PM"
        let result = DateDetection.detect(in: text)
        #expect(result.links.map(\.url.absoluteString) == ["https://example.com/2026-12-15/notes"])
        #expect(result.dates.map(\.date) == [date(2026, 12, 16, 16, in: local)])
    }

    @Test func dateLinksSurviveTheirURL() {
        let link = DateLink(start: date(2026, 12, 15, 14), duration: 5400, hasTime: true)
        #expect(link.url.scheme == DateLink.scheme)
        #expect(DateLink(url: link.url) == link)
        let day = DateLink(start: date(2026, 12, 15), duration: 0, hasTime: false)
        #expect(DateLink(url: day.url) == day)
        #expect(DateLink(url: URL(string: "https://example.com/1765803600")!) == nil)
        #expect(DateLink(url: URL(string: "x-macal-date:tomorrow")!) == nil)
    }
}

// MARK: - HTML

@Suite struct HTMLDateLinkerTests {
    private let local = TimeZone.current

    private func href(_ start: Date, duration: Int = 0, time: Bool = true) -> String {
        "<a href=\"x-macal-date:\(Int(start.timeIntervalSince1970))?duration=\(duration)&time=\(time ? 1 : 0)\">"
    }

    /// `html` with every link the linker adds taken out again.
    private func unlinked(_ html: String) -> String {
        html.replacing(/<a href="x-macal-date:[^"]*">(.*?)<\/a>/) { String($0.output.1) }
    }

    @Test func wrapsDatesInText() {
        let html = "<p>Call me on <b>December 15, 2026 at 2:00 PM</b>.</p>"
        let linked = HTMLDateLinker.link(html)
        #expect(linked == "<p>Call me on <b>\(href(date(2026, 12, 15, 14, in: local)))December 15, 2026 at 2:00 PM</a></b>.</p>")
    }

    @Test func leavesLinksMarkupAndHiddenTextAlone() {
        let html = """
            <!DOCTYPE html><html><head><title>December 18, 2026</title>\
            <style>/* December 17, 2026 at 1 PM */ p { color: red }</style></head><body>\
            <!-- December 19, 2026 at 9 AM -->\
            <img alt="December 20, 2026 at 2 PM" src="cid:x">\
            <a href="https://example.com/?d=2026-12-15">December 16, 2026 at 3 PM</a>\
            <blockquote>On December 15, 2026 at 2:00 PM you wrote:</blockquote>\
            <p>https://example.com/2026-12-21/agenda</p>\
            <script>var d = "December 22, 2026 at 2 PM";</script></body></html>
            """
        let linked = HTMLDateLinker.link(html)
        #expect(linked.components(separatedBy: "x-macal-date:").count - 1 == 1)
        #expect(linked.contains("<blockquote>On \(href(date(2026, 12, 15, 14, in: local)))December 15, 2026 at 2:00 PM</a> you wrote:</blockquote>"))
        #expect(unlinked(linked) == html)
    }

    @Test func entitiesStayInsideTheLink() {
        let html = "<div>Dec&nbsp;15, 2026 at 2:00&nbsp;PM &amp; later</div>"
        let linked = HTMLDateLinker.link(html)
        #expect(linked == "<div>\(href(date(2026, 12, 15, 14, in: local)))Dec&nbsp;15, 2026 at 2:00&nbsp;PM</a> &amp; later</div>")
    }

    @Test func aBodyEndsAnUnclosedHead() {
        let linked = HTMLDateLinker.link("<head><meta charset=utf-8><body><p>December 15, 2026 at 2 PM</p>")
        #expect(linked.contains(href(date(2026, 12, 15, 14, in: local))))
    }

    @Test func nonASCIITextKeepsItsBytes() {
        let html = "<p>Grüße – treffen wir uns am December 15, 2026 at 2 PM? 🙂</p>"
        let linked = HTMLDateLinker.link(html)
        #expect(linked.contains("Grüße – treffen"))
        #expect(linked.hasSuffix("</a>? 🙂</p>"))
        #expect(unlinked(linked) == html)
    }

    @Test func textWithoutDatesIsUnchanged() {
        let html = "<table><tr><td>Total</td><td>42.00 EUR</td></tr></table>"
        #expect(HTMLDateLinker.link(html) == html)
    }
}

// MARK: - Offered slots

@Suite struct OfferedSlotTests {
    @Test func readsTheLinesInsertAvailabilityWrote() {
        let local = TimeZone.current
        let cal = calendar(local)
        // Days just ahead, so the detector reads the year-less lines in this year.
        let base = cal.date(byAdding: .day, value: 3, to: cal.startOfDay(for: Date()))!
        let first = DateInterval(start: base.addingTimeInterval(14 * 3600), duration: 5400)
        let second = DateInterval(start: base.addingTimeInterval(24 * 3600 + 9 * 3600), duration: 1800)
        let quoted = DateInterval(start: base.addingTimeInterval(48 * 3600 + 10 * 3600), duration: 3600)
        let formatter = AvailabilityFormatter(locale: Locale(identifier: "en_US"), timeZone: local)
        let text = """
            Hi Anna,

            these times work for me:
            \(formatter.lines(for: [first, second]).joined(separator: "\n"))

            Talk soon, and see you on \(formatter.line(for: quoted).prefix(11)) anyway

            > \(formatter.line(for: quoted))
            """
        #expect(OfferedSlots.ranges(inSentText: text) == [first, second])
    }

    @Test func readsLinesInOtherZones() {
        let cal = calendar(TimeZone.current)
        let base = cal.date(byAdding: .day, value: 3, to: cal.startOfDay(for: Date()))!
        let range = DateInterval(start: base.addingTimeInterval(15 * 3600), duration: 3600)
        let formatter = AvailabilityFormatter(locale: Locale(identifier: "en_US"), timeZone: TimeZone(identifier: "America/New_York")!)
        #expect(OfferedSlots.ranges(inSentText: formatter.line(for: range)) == [range])
    }

    private let offered = [DateInterval(start: date(2026, 12, 15, 14), end: date(2026, 12, 15, 15, 30))]

    private func event(_ hour: Int, _ minute: Int = 0, duration: TimeInterval = 0, hasTime: Bool = true) -> DateInterval? {
        OfferedSlots.eventInterval(
            for: DateLink(start: date(2026, 12, 15, hour, minute), duration: duration, hasTime: hasTime),
            offered: offered, slotMinutes: 30)
    }

    @Test func theStartOfAnOfferedRangeGivesThatRange() {
        #expect(event(14) == offered[0])
        #expect(event(14, duration: 5400) == offered[0])
    }

    @Test func aTimeInsideARangeStaysWithinIt() {
        #expect(event(14, 30) == DateInterval(start: date(2026, 12, 15, 14, 30), duration: 1800))
        #expect(event(15, duration: 3600) == DateInterval(start: date(2026, 12, 15, 15), end: date(2026, 12, 15, 15, 30)))
    }

    @Test func otherTimesUseTheDetectedDurationOrOneSlot() {
        #expect(event(15, 30) == DateInterval(start: date(2026, 12, 15, 15, 30), duration: 1800))
        #expect(event(16, duration: 3600) == DateInterval(start: date(2026, 12, 15, 16), duration: 3600))
        #expect(OfferedSlots.eventInterval(
            for: DateLink(start: date(2026, 12, 15, 16), duration: 0, hasTime: true), offered: [], slotMinutes: 90)
            == DateInterval(start: date(2026, 12, 15, 16), duration: 5400))
    }

    @Test func aDayWithoutTimeHasNoInterval() {
        #expect(event(0, hasTime: false) == nil)
    }

    @Test func suggestedEventsCarryTheSubjectTimeAndSender() {
        let timed = OfferedSlots.suggestedEvent(
            for: DateLink(start: date(2026, 12, 15, 14), duration: 0, hasTime: true),
            subject: " Re: Project sync ", sender: "Anna Example <anna@example.com>",
            offered: offered, slotMinutes: 30, calendar: calendar())
        #expect(timed == SuggestedEvent(
            title: "Re: Project sync", start: date(2026, 12, 15, 14), end: date(2026, 12, 15, 15, 30), isAllDay: false,
            notes: "From: Anna Example <anna@example.com>"))

        let allDay = OfferedSlots.suggestedEvent(
            for: DateLink(start: date(2026, 12, 17, 12), duration: 0, hasTime: false),
            subject: "Launch", sender: "", offered: [], slotMinutes: 30, calendar: calendar())
        #expect(allDay == SuggestedEvent(
            title: "Launch", start: date(2026, 12, 17), end: date(2026, 12, 17), isAllDay: true, notes: ""))
    }
}

// MARK: - Settings

@Suite struct AvailabilitySettingsTests {
    @Test func standardIsNineToSixOnWeekdaysWithHalfHourSlots() {
        let standard = AvailabilitySettings.standard
        #expect(standard.dayStartMinutes == 540)
        #expect(standard.dayEndMinutes == 1080)
        #expect(standard.workdays == [2, 3, 4, 5, 6])
        #expect(standard.slotMinutes == 30)
        #expect(AvailabilitySettings.slotLengths == [30, 60, 90])
    }

    @Test func storedValuesFallBackWhenMissingOrInvalid() {
        #expect(AvailabilitySettings(dayStart: nil, dayEnd: nil, workdays: nil, slotMinutes: nil) == .standard)
        let custom = AvailabilitySettings(dayStart: 480, dayEnd: 960, workdays: "2, 4,9,x", slotMinutes: 60)
        #expect(custom == AvailabilitySettings(dayStartMinutes: 480, dayEndMinutes: 960, workdays: [2, 4], slotMinutes: 60))
        let invalid = AvailabilitySettings(dayStart: -5, dayEnd: 2000, workdays: "", slotMinutes: 45)
        #expect(invalid == AvailabilitySettings(dayStartMinutes: 540, dayEndMinutes: 1080, workdays: [], slotMinutes: 30))
        let backwards = AvailabilitySettings(dayStart: 1000, dayEnd: 600, workdays: nil, slotMinutes: nil)
        #expect(backwards == .standard)
    }

    @Test func workdaysRoundTrip() {
        #expect(AvailabilitySettings.workdaysString([6, 2, 4]) == "2,4,6")
        #expect(AvailabilitySettings.workdays(from: "2,4,6") == [2, 4, 6])
    }

    @Test func readsUserDefaults() {
        let name = "Macal-Test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        #expect(AvailabilitySettings(defaults: defaults) == .standard)
        defaults.set(600, forKey: AvailabilitySettings.Key.dayStart)
        defaults.set(900, forKey: AvailabilitySettings.Key.dayEnd)
        defaults.set("2,3", forKey: AvailabilitySettings.Key.workdays)
        defaults.set(90, forKey: AvailabilitySettings.Key.slotMinutes)
        #expect(AvailabilitySettings(defaults: defaults)
            == AvailabilitySettings(dayStartMinutes: 600, dayEndMinutes: 900, workdays: [2, 3], slotMinutes: 90))
    }
}
