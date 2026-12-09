import Foundation
import MacalCore

/// Identifies one version of one invited event: UID, the occurrence (RECURRENCE-ID as
/// written, nil for the whole event or series) and SEQUENCE.
public struct InvitationKey: Sendable, Hashable, Codable {
    public var uid: String
    public var recurrenceID: String?
    public var sequence: Int

    public init(uid: String, recurrenceID: String?, sequence: Int) {
        self.uid = uid
        self.recurrenceID = recurrenceID
        self.sequence = sequence
    }

    /// The event regardless of version: UID and RECURRENCE-ID.
    public var eventKey: String { uid + "|" + (recurrenceID ?? "") }
    /// This version: UID, RECURRENCE-ID and SEQUENCE.
    public var versionKey: String { eventKey + "|" + String(sequence) }
}

/// An iMIP invitation (METHOD:REQUEST) or cancellation (METHOD:CANCEL) found in a message.
public struct Invitation: Sendable, Hashable {
    public enum Kind: Sendable, Hashable {
        case request
        case cancel
    }

    public var kind: Kind
    public var calendar: ICalendar
    /// The event the card shows and the reply answers.
    public var event: ICalEvent

    /// Nil unless the calendar is a REQUEST or CANCEL with a VEVENT that has a UID.
    public init?(calendar: ICalendar) {
        let kind: Kind
        switch calendar.method {
        case "REQUEST": kind = .request
        case "CANCEL": kind = .cancel
        default: return nil
        }
        guard let event = calendar.primaryEvent, !event.uid.isEmpty else { return nil }
        self.kind = kind
        self.calendar = calendar
        self.event = event
    }

    public init?(data: Data) {
        guard let calendar = ICalendar.parse(data) else { return nil }
        self.init(calendar: calendar)
    }

    /// The invitation in a raw RFC 5322 message: its text/calendar part (or .ics file).
    /// Messages that do not mention a calendar type anywhere are rejected without parsing.
    public init?(rawMessage raw: Data) {
        guard Self.mayContainCalendar(raw), let parsed = try? MIMEParser.parse(raw),
              let index = Self.calendarPartIndex(in: parsed.content),
              let data = try? MIMEParser.attachmentData(raw, index: index) else { return nil }
        self.init(data: data)
    }

    /// True when the bytes contain "text/calendar", "application/ics" or ".ics" in lower,
    /// upper or capitalized case per word ("TEXT/Calendar" too). Runs on every cached Inbox
    /// message when the unanswered list is built, so it uses Foundation's substring search
    /// instead of a byte loop.
    static func mayContainCalendar(_ raw: Data) -> Bool {
        calendarNeedles.contains { raw.range(of: $0) != nil }
    }

    private static let calendarNeedles: [Data] = {
        func cases(_ word: String) -> [String] { [word.lowercased(), word.uppercased(), word.capitalized] }
        func pairs(_ first: String, _ separator: String, _ second: String) -> [String] {
            cases(first).flatMap { left in cases(second).map { left + separator + $0 } }
        }
        let texts = pairs("text", "/", "calendar") + pairs("application", "/", "ics") + cases(".ics")
        return Array(Set(texts)).map { Data($0.utf8) }
    }()

    /// The index in `content.attachments` of the part to read an invitation from: the first
    /// text/calendar part, else an application/ics part or a file named *.ics.
    public static func calendarPartIndex(in content: MessageContent) -> Int? {
        let attachments = content.attachments
        if let index = attachments.firstIndex(where: { $0.mimeType.lowercased() == "text/calendar" }) { return index }
        return attachments.firstIndex { info in
            info.mimeType.lowercased() == "application/ics"
                || (info.filename?.lowercased().hasSuffix(".ics") ?? false)
        }
    }

    public var key: InvitationKey {
        InvitationKey(
            uid: event.uid,
            recurrenceID: event.recurrenceID?.property.rawValue.trimmingCharacters(in: .whitespaces),
            sequence: event.sequence
        )
    }

    public var title: String { event.summary ?? "" }
    public var isAllDay: Bool { event.isAllDay }

    /// When the event starts, read in `localZone` where the invite has no zone.
    public func start(localZone: TimeZone = .current) -> Date? {
        event.start.flatMap { calendar.date(of: $0.value, localZone: localZone) }
    }

    /// When it ends: DTEND, else DTSTART + DURATION, else one day for an all-day event and
    /// the start for a timed one (RFC 5545 3.6.1). For all-day events this is exclusive.
    public func end(localZone: TimeZone = .current) -> Date? {
        guard let start = start(localZone: localZone) else { return nil }
        if let end = event.end, let date = calendar.date(of: end.value, localZone: localZone), date >= start {
            return date
        }
        if let duration = event.duration, duration >= 0 { return start.addingTimeInterval(duration) }
        if isAllDay { return ICalendar.gregorian(localZone).date(byAdding: .day, value: 1, to: start) }
        return start
    }

    /// The zone the organizer wrote the start in, when it differs from `localZone` at that
    /// time. Nil for all-day, UTC and floating times.
    public func organizerTimeZone(localZone: TimeZone = .current) -> TimeZone? {
        guard let value = event.start?.value, let start = start(localZone: localZone),
              let zone = calendar.timeZone(of: value, at: start) else { return nil }
        return zone.secondsFromGMT(for: start) == localZone.secondsFromGMT(for: start) ? nil : zone
    }

    /// "Every week on Tuesday" for a recurring event.
    public func recurrenceText(timeZone: TimeZone = .current) -> String? {
        event.rrule.map { RecurrenceRule.describe($0, timeZone: timeZone) }
    }

    /// The invite's attendee entry for the user, by any of their addresses.
    public func attendee(forAnyOf addresses: [String]) -> ICalAttendee? {
        event.attendee(matching: addresses)
    }

    /// True when one of the addresses is the organizer, so there is nobody to answer.
    public func isOrganized(byAnyOf addresses: [String]) -> Bool {
        guard let organizer = event.organizer?.address.lowercased() else { return false }
        return addresses.contains { $0.lowercased() == organizer }
    }

    /// The fields an update can change, for comparing versions.
    public func snapshot(localZone: TimeZone = .current) -> InvitationSnapshot {
        InvitationSnapshot(
            sequence: event.sequence, title: event.summary, start: start(localZone: localZone),
            end: end(localZone: localZone), isAllDay: isAllDay, location: event.location, recurrence: event.rrule
        )
    }
}

/// The fields of one invitation version that the card compares across updates.
public struct InvitationSnapshot: Sendable, Hashable, Codable {
    public var sequence: Int
    public var title: String?
    public var start: Date?
    public var end: Date?
    public var isAllDay: Bool
    public var location: String?
    /// The RRULE as written.
    public var recurrence: String?

    public init(sequence: Int, title: String?, start: Date?, end: Date?, isAllDay: Bool, location: String?, recurrence: String?) {
        self.sequence = sequence
        self.title = title
        self.start = start
        self.end = end
        self.isAllDay = isAllDay
        self.location = location
        self.recurrence = recurrence
    }

    /// What changed from `old` to this version, each case carrying the old value.
    public func changes(since old: InvitationSnapshot) -> [InvitationChange] {
        var changes: [InvitationChange] = []
        if start != old.start || end != old.end || isAllDay != old.isAllDay {
            changes.append(.time(oldStart: old.start, oldEnd: old.end, oldIsAllDay: old.isAllDay))
        }
        if Self.normalized(location) != Self.normalized(old.location) {
            changes.append(.location(old: old.location))
        }
        if Self.normalized(title) != Self.normalized(old.title) {
            changes.append(.title(old: old.title))
        }
        if Self.normalized(recurrence) != Self.normalized(old.recurrence) {
            changes.append(.recurrence(old: old.recurrence))
        }
        return changes
    }

    private static func normalized(_ text: String?) -> String {
        (text ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

public enum InvitationChange: Sendable, Hashable {
    case time(oldStart: Date?, oldEnd: Date?, oldIsAllDay: Bool)
    case location(old: String?)
    case title(old: String?)
    case recurrence(old: String?)
}
