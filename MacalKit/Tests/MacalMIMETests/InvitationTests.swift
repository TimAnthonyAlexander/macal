import Foundation
import MacalCore
import Testing
@testable import MacalMIME

@Suite struct InvitationParsingTests {
    private let berlin = TimeZone(identifier: "Europe/Berlin")!
    private let newYork = TimeZone(identifier: "America/New_York")!

    @Test func googleInvitationFromMessage() throws {
        let raw = InvitationFixtures.googleMessage(InvitationFixtures.google())
        let invitation = try #require(Invitation(rawMessage: raw))
        #expect(invitation.kind == .request)
        #expect(invitation.title == "Planning sync")
        #expect(invitation.event.uid == "7kukuqrfedlm2f9t2vr42q2vb4@google.com")
        #expect(invitation.event.sequence == 0)
        #expect(invitation.event.recurrenceID == nil)
        #expect(invitation.start(localZone: newYork) == utc(2026, 12, 15, 14))
        #expect(invitation.end(localZone: newYork) == utc(2026, 12, 15, 15))
        #expect(invitation.event.location == "https://meet.google.com/abc-defg-hij")
        #expect(invitation.event.description == "Agenda, notes and more\nSecond line")
        #expect(invitation.event.organizer == ICalAddress(address: "anna@example.com", name: "Anna Example"))
        #expect(invitation.event.attendees.map(\.address.address) == ["anna@example.com", "me@example.test", "ben@example.org"])

        // The folded attendee line comes back whole.
        let me = try #require(invitation.attendee(forAnyOf: ["ME@example.test"]))
        #expect(me.status == .needsAction)
        #expect(me.rsvp)
        #expect(invitation.event.attendees[2].isOptional)
        #expect(!invitation.isOrganized(byAnyOf: ["me@example.test"]))
        #expect(invitation.isOrganized(byAnyOf: ["Anna@Example.com"]))
    }

    @Test func googleMessagePrefersTheTextCalendarPart() throws {
        let raw = InvitationFixtures.googleMessage(InvitationFixtures.google())
        let content = try MIMEParser.parse(raw).content
        let index = try #require(Invitation.calendarPartIndex(in: content))
        #expect(content.attachments[index].mimeType == "text/calendar")
    }

    @Test func outlookInvitationWithWindowsZoneAndRecurrenceID() throws {
        let raw = InvitationFixtures.outlookMessage(InvitationFixtures.crlf(InvitationFixtures.outlook()))
        let invitation = try #require(Invitation(rawMessage: raw))
        #expect(invitation.event.uid == InvitationFixtures.outlookUID)
        #expect(invitation.event.sequence == 2)
        #expect(invitation.key == InvitationKey(
            uid: InvitationFixtures.outlookUID, recurrenceID: "20270112T090000", sequence: 2))
        #expect(invitation.title == "Quarterly review")
        #expect(invitation.event.location == "Room 4.12")
        #expect(invitation.start(localZone: newYork) == utc(2027, 1, 12, 9))
        #expect(invitation.end(localZone: newYork) == utc(2027, 1, 12, 10, 30))
        // Matched case-insensitively; the reply keeps the address as the invite spelled it.
        #expect(invitation.attendee(forAnyOf: ["me@example.test"])?.address.address == "Me@Example.test")
        #expect(invitation.organizerTimeZone(localZone: berlin) == nil)
        #expect(invitation.organizerTimeZone(localZone: newYork)?.identifier == "Europe/Berlin")
    }

    @Test func appleSeries() throws {
        let invitation = try #require(Invitation(data: Data(InvitationFixtures.crlf(InvitationFixtures.apple).utf8)))
        #expect(invitation.title == "Weekly 1:1")
        #expect(invitation.event.location == "Café Nero, 5th Ave")
        #expect(invitation.event.organizer?.name == "Carol Chen")
        #expect(invitation.start(localZone: berlin) == utc(2026, 12, 16, 15))
        #expect(invitation.recurrenceText(timeZone: berlin) == "Every week on Wednesday, 6 times")
        #expect(invitation.organizerTimeZone(localZone: berlin)?.identifier == "America/New_York")
    }

    @Test func cancelAndOtherMethods() {
        let cancel = Invitation(data: Data(InvitationFixtures.google(sequence: 1, method: "CANCEL").utf8))
        #expect(cancel?.kind == .cancel)
        #expect(Invitation(data: Data(InvitationFixtures.google(method: "REPLY").utf8)) == nil)
        #expect(Invitation(data: Data(InvitationFixtures.google(method: "PUBLISH").utf8)) == nil)
    }

    @Test func plainMessageIsNotAnInvitation() {
        let raw = Data("From: a@example.test\r\nSubject: Hi\r\n\r\nNo calendar here.\r\n".utf8)
        #expect(!Invitation.mayContainCalendar(raw))
        #expect(Invitation(rawMessage: raw) == nil)
        #expect(Invitation.mayContainCalendar(Data("Content-Type: TEXT/Calendar".utf8)))
    }

    @Test func allDayAndFloatingTimesUseTheLocalZone() throws {
        let text = """
            BEGIN:VCALENDAR
            METHOD:REQUEST
            BEGIN:VEVENT
            UID:all-day@example.test
            DTSTART;VALUE=DATE:20261224
            DTEND;VALUE=DATE:20261226
            SUMMARY:Holidays
            END:VEVENT
            BEGIN:VEVENT
            UID:floating@example.test
            RECURRENCE-ID:20261224T090000
            DTSTART:20261224T090000
            DURATION:PT45M
            END:VEVENT
            END:VCALENDAR
            """
        let calendar = try #require(ICalendar.parse(text))
        let allDay = try #require(Invitation(calendar: calendar))
        #expect(allDay.isAllDay)
        #expect(allDay.event.uid == "all-day@example.test")
        #expect(allDay.start(localZone: berlin) == utc(2026, 12, 23, 23))
        #expect(allDay.end(localZone: berlin) == utc(2026, 12, 25, 23))
        #expect(allDay.organizerTimeZone(localZone: berlin) == nil)

        let floating = calendar.events[1]
        let start = try #require(floating.start)
        #expect(calendar.date(of: start.value, localZone: newYork) == utc(2026, 12, 24, 14))
        #expect(floating.duration == TimeInterval(2_700))
    }

    @Test func truncatedCalendarStillParses() throws {
        let text = "BEGIN:VCALENDAR\r\nMETHOD:REQUEST\r\nBEGIN:VEVENT\r\nUID:x@example.test\r\nSUMMARY:Cut off"
        let invitation = try #require(Invitation(data: Data(text.utf8)))
        #expect(invitation.title == "Cut off")
    }
}

@Suite struct ICalTimeZoneTests {
    @Test func everyWindowsNameMapsToAKnownZone() {
        #expect(ICalTimeZones.windowsToIANA.count > 130)
        for (windows, iana) in ICalTimeZones.windowsToIANA {
            #expect(TimeZone(identifier: iana) != nil, "\(windows) → \(iana)")
        }
    }

    @Test func windowsNames() {
        #expect(ICalTimeZones.timeZone(forTZID: "W. Europe Standard Time")?.identifier == "Europe/Berlin")
        #expect(ICalTimeZones.timeZone(forTZID: "eastern standard time")?.identifier == "America/New_York")
        #expect(ICalTimeZones.timeZone(forTZID: "GMT Standard Time")?.identifier == "Europe/London")
        #expect(ICalTimeZones.timeZone(forTZID: "India Standard Time")?.identifier == "Asia/Kolkata")
        #expect(ICalTimeZones.timeZone(forTZID: "AUS Eastern Standard Time")?.identifier == "Australia/Sydney")
    }

    @Test func ianaAndPathNames() {
        #expect(ICalTimeZones.timeZone(forTZID: "America/Los_Angeles")?.identifier == "America/Los_Angeles")
        #expect(ICalTimeZones.timeZone(forTZID: "\"Europe/Paris\"")?.identifier == "Europe/Paris")
        #expect(ICalTimeZones.timeZone(forTZID: "/mozilla.org/20050126_1/Europe/Berlin")?.identifier == "Europe/Berlin")
        #expect(ICalTimeZones.timeZone(forTZID: "/softwarestudio.org/Olson_20011030_5/America/New_York")?.identifier
            == "America/New_York")
        #expect(ICalTimeZones.timeZone(forTZID: "Customized Time Zone") == nil)
    }

    @Test func displayNameOffsets() {
        #expect(ICalTimeZones.fixedOffset(inDisplayName: "(UTC+05:30) Chennai, Kolkata, Mumbai, New Delhi") == 19_800)
        #expect(ICalTimeZones.fixedOffset(inDisplayName: "(UTC-08:00) Pacific Time (US & Canada)") == -28_800)
        #expect(ICalTimeZones.fixedOffset(inDisplayName: "(UTC) Dublin, Edinburgh, Lisbon, London") == 0)
        #expect(ICalTimeZones.fixedOffset(inDisplayName: "GMT+0100") == 3_600)
        #expect(ICalTimeZones.fixedOffset(inDisplayName: "Somewhere") == nil)
    }

    /// Outlook's "Customized Time Zone": only the VTIMEZONE rules say what it is.
    @Test func customZoneFromVTimeZoneRules() throws {
        func calendar(_ start: String) -> String {
            """
            BEGIN:VCALENDAR
            METHOD:REQUEST
            BEGIN:VTIMEZONE
            TZID:Customized Time Zone
            BEGIN:STANDARD
            DTSTART:16010101T030000
            TZOFFSETFROM:+0200
            TZOFFSETTO:+0100
            RRULE:FREQ=YEARLY;INTERVAL=1;BYDAY=-1SU;BYMONTH=10
            END:STANDARD
            BEGIN:DAYLIGHT
            DTSTART:16010101T020000
            TZOFFSETFROM:+0100
            TZOFFSETTO:+0200
            RRULE:FREQ=YEARLY;INTERVAL=1;BYDAY=-1SU;BYMONTH=3
            END:DAYLIGHT
            END:VTIMEZONE
            BEGIN:VEVENT
            UID:custom@example.test
            DTSTART;TZID=Customized Time Zone:\(start)
            END:VEVENT
            END:VCALENDAR
            """
        }
        let utcZone = TimeZone(identifier: "UTC")!
        let winter = try #require(Invitation(data: Data(calendar("20270115T100000").utf8)))
        #expect(winter.start(localZone: utcZone) == utc(2027, 1, 15, 9))
        let summer = try #require(Invitation(data: Data(calendar("20270715T100000").utf8)))
        #expect(summer.start(localZone: utcZone) == utc(2027, 7, 15, 8))
        #expect(summer.organizerTimeZone(localZone: utcZone)?.secondsFromGMT() == 7_200)
        // Daylight time starts on the last Sunday of March (March 28, 2027).
        let before = try #require(Invitation(data: Data(calendar("20270327T120000").utf8)))
        #expect(before.start(localZone: utcZone) == utc(2027, 3, 27, 11))
        let after = try #require(Invitation(data: Data(calendar("20270329T120000").utf8)))
        #expect(after.start(localZone: utcZone) == utc(2027, 3, 29, 10))
    }

    @Test func displayNameWithoutRules() throws {
        let text = """
            BEGIN:VCALENDAR
            METHOD:REQUEST
            BEGIN:VEVENT
            UID:display@example.test
            DTSTART;TZID="(UTC+05:30) Chennai, Kolkata, Mumbai, New Delhi":20270115T100000
            END:VEVENT
            END:VCALENDAR
            """
        let invitation = try #require(Invitation(data: Data(text.utf8)))
        #expect(invitation.start(localZone: TimeZone(identifier: "UTC")!) == utc(2027, 1, 15, 4, 30))
    }
}

@Suite struct InvitationReplyTests {
    @Test func exactReplyForGoogleInvitation() throws {
        let invitation = try #require(Invitation(data: Data(InvitationFixtures.google().utf8)))
        let text = InvitationReply.calendarText(
            for: invitation, attendee: ICalAddress(address: "me@example.test", name: "Me Myself"),
            answer: .accept, stamp: utc(2026, 12, 9, 13))
        let expected = [
            "BEGIN:VCALENDAR",
            "PRODID:-//Macal//Macal//EN",
            "VERSION:2.0",
            "CALSCALE:GREGORIAN",
            "METHOD:REPLY",
            "BEGIN:VTIMEZONE",
            "TZID:Europe/Berlin",
            "X-LIC-LOCATION:Europe/Berlin",
            "BEGIN:DAYLIGHT",
            "TZOFFSETFROM:+0100",
            "TZOFFSETTO:+0200",
            "TZNAME:CEST",
            "DTSTART:19700329T020000",
            "RRULE:FREQ=YEARLY;BYMONTH=3;BYDAY=-1SU",
            "END:DAYLIGHT",
            "BEGIN:STANDARD",
            "TZOFFSETFROM:+0200",
            "TZOFFSETTO:+0100",
            "TZNAME:CET",
            "DTSTART:19701025T030000",
            "RRULE:FREQ=YEARLY;BYMONTH=10;BYDAY=-1SU",
            "END:STANDARD",
            "END:VTIMEZONE",
            "BEGIN:VEVENT",
            "UID:7kukuqrfedlm2f9t2vr42q2vb4@google.com",
            "SEQUENCE:0",
            "DTSTAMP:20261209T130000Z",
            "DTSTART;TZID=Europe/Berlin:20261215T150000",
            "DTEND;TZID=Europe/Berlin:20261215T160000",
            "SUMMARY:Planning sync",
            "ORGANIZER;CN=Anna Example:mailto:anna@example.com",
            "ATTENDEE;CN=Me Myself;PARTSTAT=ACCEPTED:mailto:me@example.test",
            "END:VEVENT",
            "END:VCALENDAR",
        ].joined(separator: "\r\n") + "\r\n"
        #expect(text == expected)
    }

    @Test func outlookReplyKeepsRecurrenceIDAndFoldsLongLines() throws {
        let invitation = try #require(Invitation(data: Data(InvitationFixtures.outlook().utf8)))
        let text = InvitationReply.calendarText(
            for: invitation, attendee: ICalAddress(address: "Me@Example.test", name: "Me Myself"),
            answer: .decline, stamp: utc(2026, 12, 9, 13))
        let physical = text.components(separatedBy: "\r\n").dropLast()
        #expect(physical.allSatisfy { $0.utf8.count <= 75 })
        #expect(physical.contains("UID:" + InvitationFixtures.outlookUID.prefix(71)))
        #expect(physical.contains(" " + InvitationFixtures.outlookUID.dropFirst(71)))
        #expect(physical.contains("RECURRENCE-ID;TZID=W. Europe Standard Time:20270112T090000"))
        #expect(physical.contains("SEQUENCE:2"))
        #expect(physical.contains("ATTENDEE;CN=Me Myself;PARTSTAT=DECLINED:mailto:Me@Example.test"))
        #expect(physical.contains("TZID:W. Europe Standard Time"))

        // The reply reads back as the same event.
        let reply = try #require(ICalendar.parse(text))
        #expect(reply.method == "REPLY")
        #expect(reply.events.first?.uid == InvitationFixtures.outlookUID)
        #expect(reply.events.first?.attendees.first?.status == .declined)
    }

    @Test func foldingNeverSplitsACharacter() {
        let line = "SUMMARY:" + String(repeating: "ä", count: 80)
        let folded = ICalText.fold(line)
        let lines = folded.components(separatedBy: "\r\n")
        #expect(lines.allSatisfy { $0.utf8.count <= 75 })
        #expect(lines.enumerated().map { $0.offset == 0 ? $0.element : String($0.element.dropFirst()) }.joined() == line)
    }

    @Test func replyMessage() throws {
        let invitation = try #require(Invitation(data: Data(InvitationFixtures.outlook().utf8)))
        let message = try InvitationReply.message(
            for: invitation, answer: .maybe, from: EmailAddress(name: "Me", address: "me@example.test"),
            ownAddresses: ["me@example.test"], stamp: utc(2026, 12, 9, 13), inReplyTo: "outlook-invite@contoso.example")
        #expect(message.to == [EmailAddress(name: "Bob Builder", address: "bob@contoso.example")])
        #expect(message.subject == "Tentatively Accepted: Quarterly review")
        #expect(message.body == "Me Myself has tentatively accepted this invitation.\n")
        #expect(message.inReplyTo == "outlook-invite@contoso.example")
        #expect(message.calendar?.method == "REPLY")
        #expect(message.calendar?.text.contains("PARTSTAT=TENTATIVE") == true)

        let built = try MessageBuilder.build(message, messageIDDomain: "example.test")
        let raw = String(decoding: built.raw, as: UTF8.self)
        #expect(raw.contains("Content-Type: text/calendar; charset=utf-8; method=REPLY"))
        #expect(built.recipients == ["bob@contoso.example"])
        // The calendar part survives the trip through MIME.
        let parsed = try MIMEParser.parse(built.raw)
        let index = try #require(parsed.content.attachments.firstIndex { $0.mimeType == "text/calendar" })
        let data = try MIMEParser.attachmentData(built.raw, index: index)
        #expect(String(decoding: data, as: UTF8.self) == message.calendar?.text)
    }

    @Test func refusals() throws {
        let from = EmailAddress(name: nil, address: "me@example.test")
        let cancel = try #require(Invitation(data: Data(InvitationFixtures.google(method: "CANCEL").utf8)))
        #expect(throws: InvitationReply.ReplyError.notARequest) {
            try InvitationReply.message(for: cancel, answer: .accept, from: from, ownAddresses: [], stamp: Date())
        }
        let noOrganizer = try #require(Invitation(data: Data(
            "BEGIN:VCALENDAR\r\nMETHOD:REQUEST\r\nBEGIN:VEVENT\r\nUID:x@example.test\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n".utf8)))
        #expect(throws: InvitationReply.ReplyError.noOrganizer) {
            try InvitationReply.message(for: noOrganizer, answer: .accept, from: from, ownAddresses: [], stamp: Date())
        }
    }
}

@Suite struct InvitationUpdateTests {
    private let zone = TimeZone(identifier: "Europe/Berlin")!

    @Test func timeAndLocationChanged() throws {
        let old = try #require(Invitation(data: Data(InvitationFixtures.outlook(sequence: 1).utf8)))
        let new = try #require(Invitation(data: Data(InvitationFixtures.outlook(
            sequence: 2, start: "20270112T140000", end: "20270112T150000", location: "Room 2.01").utf8)))
        #expect(old.key.eventKey == new.key.eventKey)
        #expect(old.key.versionKey != new.key.versionKey)
        let changes = new.snapshot(localZone: zone).changes(since: old.snapshot(localZone: zone))
        #expect(changes == [
            .time(oldStart: utc(2027, 1, 12, 9), oldEnd: utc(2027, 1, 12, 10, 30), oldIsAllDay: false),
            .location(old: "Room 4.12"),
        ])
    }

    @Test func resentWithoutChangesHasNoChanges() throws {
        let old = try #require(Invitation(data: Data(InvitationFixtures.google(sequence: 0).utf8)))
        let new = try #require(Invitation(data: Data(InvitationFixtures.google(sequence: 1).utf8)))
        #expect(new.snapshot(localZone: zone).changes(since: old.snapshot(localZone: zone)).isEmpty)
    }

    @Test func snapshotsRoundTripAsJSON() throws {
        let snapshot = try #require(Invitation(data: Data(InvitationFixtures.apple.utf8))).snapshot(localZone: zone)
        let decoded = try JSONDecoder().decode(InvitationSnapshot.self, from: JSONEncoder().encode(snapshot))
        #expect(decoded == snapshot)
        #expect(decoded.recurrence == "FREQ=WEEKLY;BYDAY=WE;COUNT=6")
    }
}

@Suite struct RecurrenceTextTests {
    private let zone = TimeZone(identifier: "UTC")!

    @Test func descriptions() {
        #expect(RecurrenceRule.describe("FREQ=DAILY", timeZone: zone) == "Every day")
        #expect(RecurrenceRule.describe("FREQ=WEEKLY;INTERVAL=2;BYDAY=MO,WE", timeZone: zone)
            == "Every 2 weeks on Monday and Wednesday")
        #expect(RecurrenceRule.describe("FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR", timeZone: zone) == "Every week on weekdays")
        #expect(RecurrenceRule.describe("FREQ=MONTHLY;BYDAY=-1FR", timeZone: zone) == "Every month on the last Friday")
        #expect(RecurrenceRule.describe("FREQ=YEARLY;BYMONTH=3;BYMONTHDAY=1", timeZone: zone) == "Every year on day 1 in March")
        #expect(RecurrenceRule.describe("FREQ=WEEKLY;BYDAY=TU;UNTIL=20270301T000000Z", timeZone: zone)
            == "Every week on Tuesday, until Mar 1, 2027")
        #expect(RecurrenceRule.describe("FREQ=SECONDLY", timeZone: zone) == "Repeats")
    }
}
