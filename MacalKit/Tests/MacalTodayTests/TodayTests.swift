import Foundation
import MacalCore
import Testing
@testable import MacalToday

private let berlin: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "Europe/Berlin")!
    return calendar
}()

/// 2026-12-09 at `hour`:`minute` in Berlin.
private func at(_ hour: Int, _ minute: Int = 0, day: Int = 9) -> Date {
    berlin.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))!
}

private func slot(_ id: String, _ start: Date, _ end: Date, allDay: Bool = false) -> AgendaSlot {
    AgendaSlot(id: id, start: start, end: end, isAllDay: allDay)
}

// MARK: - Agenda

struct TodayAgendaTests {
    @Test func allDayFirstThenTimedByStart() {
        let slots = [
            slot("late", at(15), at(16)),
            slot("holiday", at(0), at(0, day: 10), allDay: true),
            slot("early", at(9), at(10)),
            slot("earlyShort", at(9), at(9, 30)),
        ]
        #expect(TodayAgenda.ordered(slots).map(\.id) == ["holiday", "earlyShort", "early", "late"])
    }

    @Test func nextIsTheEarliestTimedEventNotOver() {
        let slots = [
            slot("holiday", at(0), at(0, day: 10), allDay: true),
            slot("standup", at(9), at(9, 15)),
            slot("review", at(10), at(11)),
            slot("lunch", at(12), at(13)),
        ]
        #expect(TodayAgenda.next(in: slots, now: at(8))?.id == "standup")
        // Running: still the next one.
        #expect(TodayAgenda.next(in: slots, now: at(10, 30))?.id == "review")
        // Ended exactly now: the following one.
        #expect(TodayAgenda.next(in: slots, now: at(11))?.id == "lunch")
        #expect(TodayAgenda.next(in: slots, now: at(14)) == nil)
        #expect(TodayAgenda.next(in: [slots[0]], now: at(8)) == nil)
    }

    @Test func relativeLabels() {
        let review = slot("review", at(10), at(11))
        #expect(TodayAgenda.relativeLabel(for: review, now: at(9, 35)) == "in 25 min")
        #expect(TodayAgenda.relativeLabel(for: review, now: at(9, 59).addingTimeInterval(30)) == "in 1 min")
        #expect(TodayAgenda.relativeLabel(for: review, now: at(9)) == "in 1 hr")
        #expect(TodayAgenda.relativeLabel(for: review, now: at(8, 40)) == "in 1 hr 20 min")
        #expect(TodayAgenda.relativeLabel(for: review, now: at(10)) == "now")
        #expect(TodayAgenda.relativeLabel(for: review, now: at(10, 59)) == "now")
        #expect(TodayAgenda.relativeLabel(for: review, now: at(11)) == nil)
    }

    @Test func tomorrowShowsFrom18() {
        let tomorrow = [
            slot("trip", at(0, day: 10), at(0, day: 11), allDay: true),
            slot("dentist", at(11, day: 10), at(12, day: 10)),
            slot("breakfast", at(8, day: 10), at(9, day: 10)),
        ]
        #expect(TodayAgenda.tomorrowFirst(in: tomorrow, now: at(17, 59), calendar: berlin) == nil)
        #expect(TodayAgenda.tomorrowFirst(in: tomorrow, now: at(18), calendar: berlin)?.id == "breakfast")
        #expect(TodayAgenda.tomorrowFirst(in: tomorrow, now: at(23, 59), calendar: berlin)?.id == "breakfast")
        // Only all-day events: the first of them.
        #expect(TodayAgenda.tomorrowFirst(in: [tomorrow[0]], now: at(19), calendar: berlin)?.id == "trip")
        #expect(TodayAgenda.tomorrowFirst(in: [], now: at(19), calendar: berlin) == nil)
        #expect(!TodayAgenda.showsTomorrow(at: at(0), calendar: berlin))
        #expect(TodayAgenda.showsTomorrow(at: at(18), calendar: berlin))
    }

    @Test func daysFollowTheCalendar() {
        let today = TodayAgenda.day(of: at(13), calendar: berlin)
        #expect(today.start == at(0))
        #expect(today.end == at(0, day: 10))
        let tomorrow = TodayAgenda.dayAfter(at(23, 30), calendar: berlin)
        #expect(tomorrow.start == at(0, day: 10))
        #expect(tomorrow.end == at(0, day: 11))
    }
}

// MARK: - Meeting people

struct MeetingPeopleTests {
    @Test func mailtoAddressesOnly() {
        #expect(MeetingPeople.address(of: URL(string: "mailto:Anna@Example.com")!) == "anna@example.com")
        #expect(MeetingPeople.address(of: URL(string: "MAILTO:bob@example.com")!) == "bob@example.com")
        #expect(MeetingPeople.address(of: URL(string: "mailto:anna%40example.com?subject=Hi")!) == "anna@example.com")
        #expect(MeetingPeople.address(of: URL(string: "urn:uuid:12345678")!) == nil)
        #expect(MeetingPeople.address(of: URL(string: "https://example.com/principals/anna")!) == nil)
        #expect(MeetingPeople.address(of: URL(string: "mailto:")!) == nil)
    }

    @Test func userIsExcluded() {
        let participants = [
            MeetingParticipant(url: URL(string: "mailto:anna@example.com")!),
            MeetingParticipant(url: URL(string: "mailto:ME@work.example")!),
            MeetingParticipant(url: URL(string: "mailto:me-too@example.com")!, isCurrentUser: true),
            MeetingParticipant(url: URL(string: "mailto:ANNA@example.com")!),
            MeetingParticipant(url: URL(string: "urn:uuid:1")!),
        ]
        #expect(MeetingPeople.addresses(of: participants, excluding: [" me@Work.example "]) == ["anna@example.com"])
    }

    @Test func messagesGroupUnderTheFirstEventOfTheirSender() {
        func message(_ uid: UInt32, from address: String) -> MessageSummary {
            MessageSummary(
                accountID: UUID(), folderPath: "INBOX", uidValidity: 1, uid: uid, messageID: nil,
                subject: "S\(uid)", from: [EmailAddress(name: nil, address: address)], to: [], cc: [],
                date: .now, flags: [], size: 1, hasAttachments: false
            )
        }
        let messages = [
            message(1, from: "Bob@example.com"),
            message(2, from: "anna@example.com"),
            message(3, from: "stranger@example.com"),
            message(4, from: "bob@example.com"),
        ]
        let groups = MeetingPeople.group(messages, by: [
            (id: "standup", addresses: ["bob@example.com"]),
            (id: "review", addresses: ["anna@example.com", "bob@example.com"]),
            (id: "empty", addresses: ["carol@example.com"]),
        ])
        #expect(groups.map(\.eventID) == ["standup", "review"])
        #expect(groups[0].messages.map(\.uid) == [1, 4])
        #expect(groups[1].messages.map(\.uid) == [2])
    }
}

// MARK: - Navigation

struct TodayNavigationTests {
    private let columns = [["a1", "a2", "a3"], ["m1"]]

    @Test func startsAtTheFirstRow() {
        #expect(TodayNavigation.target(after: .down, from: nil, columns: columns) == "a1")
        #expect(TodayNavigation.target(after: .up, from: "gone", columns: columns) == "a1")
        #expect(TodayNavigation.target(after: .down, from: nil, columns: [[], ["m1"]]) == "m1")
        #expect(TodayNavigation.target(after: .down, from: nil, columns: [[], []]) == nil)
    }

    @Test func upAndDownStayInTheColumn() {
        #expect(TodayNavigation.target(after: .down, from: "a1", columns: columns) == "a2")
        #expect(TodayNavigation.target(after: .down, from: "a3", columns: columns) == "a3")
        #expect(TodayNavigation.target(after: .up, from: "a1", columns: columns) == "a1")
        #expect(TodayNavigation.target(after: .up, from: "a3", columns: columns) == "a2")
    }

    @Test func leftAndRightSwitchColumns() {
        #expect(TodayNavigation.target(after: .right, from: "a3", columns: columns) == "m1")
        #expect(TodayNavigation.target(after: .left, from: "m1", columns: columns) == "a1")
        #expect(TodayNavigation.target(after: .right, from: "m1", columns: columns) == "m1")
        #expect(TodayNavigation.target(after: .left, from: "a2", columns: columns) == "a2")
        // Empty columns are skipped.
        #expect(TodayNavigation.target(after: .right, from: "a2", columns: [["a1", "a2"], [], ["x1", "x2", "x3"]]) == "x2")
    }

    @Test func searchFindsTheMessageBySenderOrSubject() {
        func message(from address: String?, subject: String) -> MessageSummary {
            MessageSummary(
                accountID: UUID(), folderPath: "INBOX", uidValidity: 1, uid: 1, messageID: nil,
                subject: subject, from: address.map { [EmailAddress(name: "Anna", address: $0)] } ?? [],
                to: [], cc: [], date: .now, flags: [], size: 1, hasAttachments: false
            )
        }
        let bySender = TodayNavigation.searchText(locating: message(from: " Anna@Example.com", subject: "Plan"))
        #expect(bySender == "from:anna@example.com")
        #expect(SearchQueryParser.parse(bySender ?? "").from.map(\.text) == ["anna@example.com"])

        let bySubject = TodayNavigation.searchText(locating: message(from: nil, subject: "Q4 \"final\" plan"))
        #expect(SearchQueryParser.parse(bySubject ?? "").subject.map(\.text) == ["Q4  final  plan"])
        #expect(TodayNavigation.searchText(locating: message(from: "", subject: "  ")) == nil)
    }
}
