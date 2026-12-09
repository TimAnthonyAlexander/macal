import Foundation
import MacalAuth
import MacalCore
import MacalMIME
import Testing
@testable import MacalLibrary

// MARK: - Fixtures

private func utcDate(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 0) -> Date {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    return calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
}

/// A small iMIP calendar object. Times in UTC.
private func calendarText(
    uid: String, sequence: Int = 0, method: String = "REQUEST", start: String = "20261215T140000Z",
    end: String = "20261215T150000Z", organizer: String = "anna@example.com", myStatus: String = "NEEDS-ACTION",
    location: String = "Room 1"
) -> String {
    [
        "BEGIN:VCALENDAR", "PRODID:-//Example//Test//EN", "VERSION:2.0", "METHOD:\(method)",
        "BEGIN:VEVENT", "UID:\(uid)", "SEQUENCE:\(sequence)", "DTSTAMP:20261209T100000Z",
        "DTSTART:\(start)", "DTEND:\(end)", "SUMMARY:Event \(uid)", "LOCATION:\(location)",
        "ORGANIZER;CN=Organizer:mailto:\(organizer)",
        "ATTENDEE;PARTSTAT=\(myStatus);RSVP=TRUE;CN=Me:mailto:me@example.test",
        "END:VEVENT", "END:VCALENDAR",
    ].joined(separator: "\r\n") + "\r\n"
}

/// An Exchange-shaped message: alternative { text/plain, text/calendar }.
private func inviteMessage(_ calendar: String) -> Data {
    Data("""
        From: Organizer <anna@example.com>\r
        To: me@example.test\r
        Subject: Invitation\r
        Message-ID: <invite@example.com>\r
        Date: Wed, 09 Dec 2026 10:00:00 +0000\r
        MIME-Version: 1.0\r
        Content-Type: multipart/alternative; boundary="b"\r
        \r
        --b\r
        Content-Type: text/plain; charset=utf-8\r
        \r
        You are invited.\r
        --b\r
        Content-Type: text/calendar; charset=utf-8; method=REQUEST\r
        \r
        \(calendar)--b--\r

        """.utf8)
}

/// A `UserDefaults` suite of its own, removed when `body` returns.
private func withDefaults(_ body: (UserDefaults) async throws -> Void) async rethrows {
    let name = "Macal-Test-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: name)!
    defer { defaults.removePersistentDomain(forName: name) }
    try await body(defaults)
}

// MARK: - Store

@Suite(.timeLimit(.minutes(1)))
struct InvitationStoreTests {
    private let key = InvitationKey(uid: "a@example.test", recurrenceID: nil, sequence: 1)

    private func snapshot(_ sequence: Int, location: String) -> InvitationSnapshot {
        InvitationSnapshot(sequence: sequence, title: "T", start: utcDate(2026, 12, 15, 14), end: utcDate(2026, 12, 15, 15),
                           isAllDay: false, location: location, recurrence: nil)
    }

    @Test func answersAndVersionsPersist() async {
        await withDefaults { defaults in
            let store = InvitationStore(defaults: defaults)
            #expect(store.record(for: key) == nil)
            store.noteVersion(snapshot(0, location: "A"), for: key)
            store.noteVersion(snapshot(1, location: "B"), for: key)
            store.noteVersion(snapshot(1, location: "ignored"), for: key)
            store.setAnswer(.accept, sequence: 1, for: key, now: utcDate(2026, 12, 9))
            store.setCalendar("cal-1", copy: InvitationCalendarCopy(calendarItemIdentifier: "item-1", calendarID: "cal-1"), for: key)

            let reopened = InvitationStore(defaults: defaults)
            let record = reopened.record(for: InvitationKey(uid: "a@example.test", recurrenceID: nil, sequence: 7))
            #expect(record?.answer == .accept)
            #expect(record?.answeredSequence == 1)
            #expect(record?.answeredAt == utcDate(2026, 12, 9))
            #expect(record?.calendarID == "cal-1")
            #expect(record?.calendarCopy?.calendarItemIdentifier == "item-1")
            #expect(record?.versions.map(\.location) == ["A", "B"])
            #expect(record?.version(before: 1)?.location == "A")
            #expect(record?.version(before: 0) == nil)
        }
    }

    @Test func occurrencesAreSeparateEvents() async {
        await withDefaults { defaults in
            let store = InvitationStore(defaults: defaults)
            store.setAnswer(.decline, sequence: 0, for: key)
            let occurrence = InvitationKey(uid: key.uid, recurrenceID: "20270112T090000", sequence: 0)
            #expect(store.record(for: occurrence) == nil)
        }
    }

    @Test func restoreAnswerKeepsVersions() async {
        await withDefaults { defaults in
            let store = InvitationStore(defaults: defaults)
            store.noteVersion(snapshot(0, location: "A"), for: key)
            let before = store.setAnswer(.maybe, sequence: 0, for: key)
            store.restoreAnswer(before, for: key)
            #expect(store.record(for: key)?.answer == nil)
            #expect(store.record(for: key)?.versions.count == 1)
        }
    }

    @Test func answerChangesAreObservable() async {
        await withDefaults { defaults in
            let store = InvitationStore(defaults: defaults)
            let changes = store.answerChanges()
            store.noteVersion(snapshot(0, location: "A"), for: key)  // not an answer change
            store.setAnswer(.accept, sequence: 0, for: key)
            var iterator = changes.makeAsyncIterator()
            #expect(await iterator.next() != nil)
        }
    }
}

// MARK: - Service

@Suite(.timeLimit(.minutes(1)))
struct InvitationServiceTests {
    struct Harness {
        let store: MailStore
        let account: MailAccount
        let smtp: FakeSender
        let service: InvitationService
    }

    static let now = utcDate(2026, 12, 9, 12)

    private func withService(
        smtp: FakeSender = FakeSender(), messages: [(uid: UInt32, date: Date, raw: Data)],
        _ body: (Harness) async throws -> Void
    ) async throws {
        let account = makeAccount("me")
        try await withDefaults { defaults in
            try await withTemporaryStore { store in
                let summaries = messages.map { makeSummary(account.id, "INBOX", uid: $0.uid, date: $0.date) }
                try await seed(store, folders: [
                    makeFolder(account.id, "INBOX", role: .inbox), makeFolder(account.id, "Sent", role: .sent),
                ], summaries: summaries)
                for (summary, message) in zip(summaries, messages) {
                    try await store.storeRawBody(message.raw, for: summary)
                }
                let accounts = InMemoryAccountRepository([account])
                let provider = DefaultCredentialProvider(store: InMemoryCredentialStore([account.id: testCredential(for: account)]))
                let library = GRDBMailLibrary(
                    store: store, accounts: accounts,
                    sessionPool: MailSessionPool(sessionFactory: FakeIMAPServer(), credentials: provider))
                let outbox = DefaultMailOutbox(
                    accounts: accounts, credentials: provider, store: store, library: library,
                    writeSessions: MailWriteSessionPool(sessionFactory: FakeWriteServer(), credentials: provider),
                    smtp: smtp, graph: FakeSender(), refresher: RecordingRefresher())
                let service = InvitationService(
                    store: store, library: library, accounts: accounts, outbox: outbox,
                    records: InvitationStore(defaults: defaults), localZone: TimeZone(identifier: "UTC")!,
                    now: { Self.now })
                try await body(Harness(store: store, account: account, smtp: smtp, service: service))
            }
        }
    }

    private func message(_ uid: UInt32, day: Int, _ calendar: String) -> (uid: UInt32, date: Date, raw: Data) {
        (uid, utcDate(2026, 12, day, 9), inviteMessage(calendar))
    }

    @Test func unansweredListFollowsTheRules() async throws {
        let messages = [
            message(1, day: 1, calendarText(uid: "a")),
            (UInt32(2), utcDate(2026, 12, 2, 9), rawMessage(subject: "Plain", body: "No invitation")),
            message(3, day: 3, calendarText(uid: "canceled")),
            message(4, day: 4, calendarText(uid: "canceled", sequence: 1, method: "CANCEL")),
            message(5, day: 5, calendarText(uid: "past", start: "20261201T140000Z", end: "20261201T150000Z")),
            message(6, day: 6, calendarText(uid: "accepted-elsewhere", myStatus: "ACCEPTED")),
            message(7, day: 7, calendarText(uid: "a", sequence: 1)),
            message(8, day: 8, calendarText(uid: "mine", organizer: "me@example.test")),
            message(9, day: 9, calendarText(uid: "b")),
        ]
        try await withService(messages: messages) { h in
            let list = await firstValue(of: h.service.unansweredInvitations()) { !$0.isEmpty }
            // One message per event (the newest version), newest first.
            #expect(list?.map(\.uid) == [9, 7])
        }
    }

    @Test func answeringSendsTheReplyAndLeavesTheList() async throws {
        let messages = [message(1, day: 1, calendarText(uid: "a", sequence: 3))]
        try await withService(messages: messages) { h in
            let stream = h.service.unansweredInvitations()
            var iterator = stream.makeAsyncIterator()
            let first = await iterator.next()
            #expect(first?.map(\.uid) == [1])

            let summary = try #require(first?.first)
            let invitation = try #require(await h.service.invitation(in: summary))
            #expect(h.service.status(of: invitation).answer == nil)
            try await h.service.answer(.accept, to: invitation, in: summary)

            #expect(await iterator.next() == [])
            let status = h.service.status(of: invitation)
            #expect(status.answer == .accept)
            #expect(!status.answeredElsewhere)
            #expect(!status.isNewerThanAnswer)

            // The reply went out through the outbox, to the organizer, from the receiving account.
            let sent = try #require(h.smtp.sent.withLock { $0 }.first)
            #expect(h.smtp.count == 1)
            #expect(sent.from == "me@example.test")
            #expect(sent.recipients == ["anna@example.com"])
            let raw = String(decoding: sent.raw, as: UTF8.self)
            #expect(raw.contains("Subject: Accepted: Event a"))
            #expect(raw.contains("In-Reply-To: <1@example.test>"))
            #expect(raw.contains("Content-Type: text/calendar; charset=utf-8; method=REPLY"))
            #expect(raw.contains("METHOD:REPLY"))
            #expect(raw.contains("UID:a\r\n"))
            #expect(raw.contains("SEQUENCE:3\r\n"))
            #expect(raw.contains("ATTENDEE;CN=Me;PARTSTAT=ACCEPTED:mailto:me@example.test"))
        }
    }

    @Test func failedSendTakesTheAnswerBack() async throws {
        let failing = FakeSender(failingWith: MailLibraryError.messageUnavailable)
        let messages = [message(1, day: 1, calendarText(uid: "a"))]
        try await withService(smtp: failing, messages: messages) { h in
            let summary = try #require(try await h.store.messages(h.account.id, "INBOX").first)
            let invitation = try #require(await h.service.invitation(in: summary))
            await #expect(throws: MailLibraryError.messageUnavailable) {
                try await h.service.answer(.decline, to: invitation, in: summary)
            }
            #expect(h.service.status(of: invitation).answer == nil)
            let list = await firstValue(of: h.service.unansweredInvitations()) { _ in true }
            #expect(list?.map(\.uid) == [1])
        }
    }

    @Test func organizerAnswersWithoutSending() async throws {
        let messages = [message(1, day: 1, calendarText(uid: "mine", organizer: "me@example.test"))]
        try await withService(messages: messages) { h in
            let summary = try #require(try await h.store.messages(h.account.id, "INBOX").first)
            let invitation = try #require(await h.service.invitation(in: summary))
            #expect(h.service.status(of: invitation).isOrganizer)
            try await h.service.answer(.accept, to: invitation, in: summary)
            #expect(h.smtp.count == 0)
        }
    }

    @Test func updateShowsWhatChanged() async throws {
        let messages = [
            message(1, day: 1, calendarText(uid: "a", sequence: 0)),
            message(2, day: 2, calendarText(uid: "a", sequence: 1, start: "20261216T140000Z", end: "20261216T150000Z",
                                            location: "Room 2")),
        ]
        try await withService(messages: messages) { h in
            let summaries = try await h.store.messages(h.account.id, "INBOX")
            let old = try #require(summaries.first { $0.uid == 1 })
            let new = try #require(summaries.first { $0.uid == 2 })
            let first = try #require(await h.service.invitation(in: old))
            #expect(!h.service.status(of: first).isUpdate)
            try await h.service.answer(.accept, to: first, in: old)

            let update = try #require(await h.service.invitation(in: new))
            let status = h.service.status(of: update)
            #expect(status.isUpdate)
            #expect(status.answer == .accept)
            #expect(status.isNewerThanAnswer)
            #expect(status.changes == [
                .time(oldStart: utcDate(2026, 12, 15, 14), oldEnd: utcDate(2026, 12, 15, 15), oldIsAllDay: false),
                .location(old: "Room 1"),
            ])
        }
    }

    @Test func cancellationIsReadToo() async throws {
        let messages = [message(1, day: 1, calendarText(uid: "a", sequence: 1, method: "CANCEL"))]
        try await withService(messages: messages) { h in
            let summary = try #require(try await h.store.messages(h.account.id, "INBOX").first)
            let invitation = try #require(await h.service.invitation(in: summary))
            #expect(invitation.kind == .cancel)
            #expect(!h.service.status(of: invitation).isUpdate)
        }
    }
}

// MARK: - Card text

@Suite struct InvitationFormattingTests {
    private let format = InvitationFormatting(
        timeZone: TimeZone(identifier: "Europe/Berlin")!, locale: Locale(identifier: "en_US"), now: utcDate(2026, 12, 9))

    /// ICU puts narrow and thin spaces into times and ranges.
    private func plain(_ text: String) -> String {
        text.replacingOccurrences(of: "\u{202F}", with: " ").replacingOccurrences(of: "\u{2009}", with: " ")
    }

    @Test func times() {
        #expect(plain(format.timeText(start: utcDate(2026, 12, 15, 14), end: utcDate(2026, 12, 15, 15), isAllDay: false))
            == "Tue, Dec 15, 3:00 – 4:00 PM")
        #expect(plain(format.timeText(start: utcDate(2026, 12, 15, 22), end: utcDate(2026, 12, 16, 1), isAllDay: false))
            == "Tue, Dec 15, 11:00 PM – Wed, Dec 16, 2:00 AM")
        #expect(plain(format.timeText(start: utcDate(2027, 1, 12, 9), end: utcDate(2027, 1, 12, 10), isAllDay: false))
            == "Tue, Jan 12, 2027, 10:00 – 11:00 AM")
    }

    @Test func allDay() {
        let berlinMidnight = utcDate(2026, 12, 23, 23)
        #expect(format.timeText(start: berlinMidnight, end: berlinMidnight.addingTimeInterval(86_400), isAllDay: true)
            == "Thu, Dec 24")
        #expect(format.timeText(start: berlinMidnight, end: berlinMidnight.addingTimeInterval(2 * 86_400), isAllDay: true)
            == "Thu, Dec 24 – Fri, Dec 25")
    }

    @Test func organizerZone() {
        let newYork = TimeZone(identifier: "America/New_York")!
        #expect(plain(format.organizerTimeText(start: utcDate(2026, 12, 15, 14), end: utcDate(2026, 12, 15, 15), zone: newYork))
            == "9:00 – 10:00 AM in New York")
        // A different day there.
        let tokyo = TimeZone(identifier: "Asia/Tokyo")!
        #expect(plain(format.organizerTimeText(start: utcDate(2026, 12, 15, 16), end: utcDate(2026, 12, 15, 17), zone: tokyo))
            == "Wed, Dec 16, 1:00 – 2:00 AM in Tokyo")
        #expect(InvitationFormatting.place(of: TimeZone(secondsFromGMT: 19_800)!, at: Date(), locale: format.locale) == "GMT+5:30")
        #expect(InvitationFormatting.place(of: TimeZone(secondsFromGMT: -7_200)!, at: Date(), locale: format.locale) == "GMT-2")
    }

    @Test func changes() {
        #expect(plain(format.changeText(.time(oldStart: utcDate(2026, 12, 15, 14), oldEnd: utcDate(2026, 12, 15, 15), oldIsAllDay: false)))
            == "Was Tue, Dec 15, 3:00 – 4:00 PM")
        #expect(format.changeText(.location(old: "Room 1")) == "Location was Room 1")
        #expect(format.changeText(.location(old: nil)) == "Location added")
        #expect(format.changeText(.title(old: "Sync")) == "Title was Sync")
        #expect(format.changeText(.recurrence(old: "FREQ=DAILY")) == "Repeat changed")
    }
}

@Suite struct RecurrencePatternTests {
    @Test func pattern() throws {
        let pattern = try #require(RecurrenceRule.Pattern(
            "FREQ=MONTHLY;INTERVAL=2;BYDAY=-1FR,2MO;BYSETPOS=1;COUNT=5", timeZone: TimeZone(identifier: "UTC")!))
        #expect(pattern.frequency == .monthly)
        #expect(pattern.interval == 2)
        #expect(pattern.days == [.init(weekday: 6, ordinal: -1), .init(weekday: 2, ordinal: 2)])
        #expect(pattern.setPositions == [1])
        #expect(pattern.count == 5)
        #expect(pattern.until == nil)

        let until = try #require(RecurrenceRule.Pattern("FREQ=YEARLY;BYMONTH=3,9;BYMONTHDAY=1;UNTIL=20280301T000000Z"))
        #expect(until.months == [3, 9])
        #expect(until.monthDays == [1])
        #expect(until.until == utcDate(2028, 3, 1))
        let floatingUntil = RecurrenceRule.Pattern("FREQ=DAILY;UNTIL=20280301", timeZone: TimeZone(identifier: "Europe/Berlin")!)
        #expect(floatingUntil?.until == utcDate(2028, 2, 29, 23))

        #expect(RecurrenceRule.Pattern("FREQ=HOURLY") == nil)
        #expect(RecurrenceRule.Pattern("INTERVAL=2") == nil)
    }
}

// MARK: - Time strip

@Suite struct InvitationTimelineTests {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    @Test func windowAroundAnHourLongEvent() {
        let window = InvitationTimeline.window(start: utcDate(2026, 12, 15, 14), end: utcDate(2026, 12, 15, 15), calendar: calendar)
        #expect(window == DateInterval(start: utcDate(2026, 12, 15, 12), end: utcDate(2026, 12, 15, 16)))
    }

    @Test func windowStaysInsideTheDay() {
        let early = InvitationTimeline.window(start: utcDate(2026, 12, 15, 0), end: utcDate(2026, 12, 15, 1), calendar: calendar)
        #expect(early == DateInterval(start: utcDate(2026, 12, 15, 0), end: utcDate(2026, 12, 15, 4)))
        let late = InvitationTimeline.window(start: utcDate(2026, 12, 15, 23), end: utcDate(2026, 12, 16, 2), calendar: calendar)
        #expect(late == DateInterval(start: utcDate(2026, 12, 15, 20), end: utcDate(2026, 12, 16, 0)))
    }

    @Test func overlapsAndFractions() {
        let a = utcDate(2026, 12, 15, 14), b = utcDate(2026, 12, 15, 15), c = utcDate(2026, 12, 15, 16)
        #expect(InvitationTimeline.overlaps(a, c, b, c))
        #expect(!InvitationTimeline.overlaps(a, b, b, c))
        let window = DateInterval(start: a, end: c)
        #expect(InvitationTimeline.fraction(of: b, in: window) == 0.5)
        #expect(InvitationTimeline.fraction(of: utcDate(2026, 12, 15, 20), in: window) == 1)
    }
}
