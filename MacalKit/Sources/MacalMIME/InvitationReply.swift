import Foundation
import MacalCore

/// The answer to an invitation as iMIP (RFC 6047): a METHOD:REPLY calendar object for the
/// organizer, inside a normal message.
public enum InvitationReply {
    public enum Answer: String, Sendable, Hashable, Codable, CaseIterable {
        case accept, maybe, decline

        public var participationStatus: ICalParticipationStatus {
            switch self {
            case .accept: .accepted
            case .maybe: .tentative
            case .decline: .declined
            }
        }
    }

    public enum ReplyError: Error, Sendable, Hashable, LocalizedError {
        /// The invitation names no organizer to answer to.
        case noOrganizer
        /// The organizer's address cannot be used as a recipient.
        case invalidOrganizer(String)
        /// Only REQUESTs are answered.
        case notARequest

        public var errorDescription: String? {
            switch self {
            case .noOrganizer: "The invitation doesn’t say who sent it, so there is nobody to answer."
            case .invalidOrganizer(let address): "The organizer’s address “\(address)” can’t receive mail."
            case .notARequest: "Only invitations can be answered."
            }
        }
    }

    public static let productID = "-//Macal//Macal//EN"

    /// The REPLY calendar object, folded, with CRLF line endings and a final CRLF.
    ///
    /// The VEVENT carries UID, RECURRENCE-ID, SEQUENCE, DTSTART/DTEND (or DURATION), SUMMARY
    /// and ORGANIZER exactly as the invitation wrote them, a DTSTAMP of `stamp`, and one
    /// ATTENDEE: `attendee` with PARTSTAT set to the answer. VTIMEZONEs that those
    /// properties reference are copied from the invitation.
    public static func calendarText(
        for invitation: Invitation, attendee: ICalAddress, answer: Answer, stamp: Date
    ) -> String {
        let event = invitation.event
        func echo(_ name: String) -> [String] {
            event.component.property(name).map { [$0.contentLine] } ?? []
        }
        var eventLines = echo("UID") + echo("RECURRENCE-ID")
        eventLines.append("SEQUENCE:\(event.sequence)")
        eventLines.append("DTSTAMP:" + utcStamp(stamp))
        eventLines += echo("DTSTART") + echo("DTEND") + echo("DURATION") + echo("SUMMARY") + echo("ORGANIZER")

        var attendeeProperty = ICalProperty(name: "ATTENDEE", rawValue: "mailto:" + attendee.address)
        if let name = attendee.name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            attendeeProperty.parameters.append(("CN", [name]))
        }
        attendeeProperty.parameters.append(("PARTSTAT", [answer.participationStatus.rawValue]))
        eventLines.append(attendeeProperty.contentLine)

        var zoneIDs: [String] = []
        for name in ["DTSTART", "DTEND", "RECURRENCE-ID"] {
            if let tzid = event.component.property(name)?.parameter("TZID"), !zoneIDs.contains(tzid) { zoneIDs.append(tzid) }
        }
        let zones = zoneIDs.compactMap { id in
            invitation.calendar.root.components("VTIMEZONE").first {
                $0.property("TZID")?.rawValue.trimmingCharacters(in: .whitespaces) == id
            }
        }

        var lines = [
            "BEGIN:VCALENDAR",
            "PRODID:" + productID,
            "VERSION:2.0",
            "CALSCALE:GREGORIAN",
            "METHOD:REPLY",
        ]
        lines += zones.flatMap(\.contentLines)
        lines.append("BEGIN:VEVENT")
        lines += eventLines
        lines.append("END:VEVENT")
        lines.append("END:VCALENDAR")
        return lines.map(ICalText.fold).joined(separator: "\r\n") + "\r\n"
    }

    /// The message that answers `invitation`: to the organizer, from `from` (the account
    /// that received it), subject "Accepted: …", a one-line text body and the REPLY as a
    /// text/calendar alternative. The attendee is the invite's entry for one of
    /// `ownAddresses` (keeping the address as the invite spelled it), else `from`.
    public static func message(
        for invitation: Invitation, answer: Answer, from: EmailAddress, ownAddresses: [String],
        stamp: Date, inReplyTo: String? = nil
    ) throws -> OutgoingMessage {
        guard invitation.kind == .request else { throw ReplyError.notARequest }
        guard let organizer = invitation.event.organizer else { throw ReplyError.noOrganizer }
        let organizerAddress = organizer.address.trimmingCharacters(in: .whitespaces)
        guard organizerAddress.contains("@"), !organizerAddress.contains(where: { $0.isWhitespace || $0 == "<" || $0 == ">" }) else {
            throw ReplyError.invalidOrganizer(organizer.address)
        }

        let matched = invitation.attendee(forAnyOf: ownAddresses + [from.address])
        let name = matched?.address.name ?? from.name
        let attendee = ICalAddress(address: matched?.address.address ?? from.address, name: name)
        let text = calendarText(for: invitation, attendee: attendee, answer: answer, stamp: stamp)

        let title = invitation.title.isEmpty ? "Invitation" : invitation.title
        let who = name?.isEmpty == false ? name! : attendee.address
        return OutgoingMessage(
            from: from,
            to: [EmailAddress(name: organizer.name, address: organizerAddress)],
            subject: subjectPrefix(answer) + title,
            body: "\(who) \(verb(answer)) this invitation.\n",
            inReplyTo: inReplyTo,
            references: inReplyTo.map { [$0] } ?? [],
            calendar: OutgoingCalendarPart(method: "REPLY", text: text)
        )
    }

    static func subjectPrefix(_ answer: Answer) -> String {
        switch answer {
        case .accept: "Accepted: "
        case .maybe: "Tentatively Accepted: "
        case .decline: "Declined: "
        }
    }

    static func verb(_ answer: Answer) -> String {
        switch answer {
        case .accept: "has accepted"
        case .maybe: "has tentatively accepted"
        case .decline: "has declined"
        }
    }

    static func utcStamp(_ date: Date) -> String {
        let calendar = ICalendar.gregorian(TimeZone(identifier: "UTC")!)
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return String(format: "%04d%02d%02dT%02d%02d%02dZ", parts.year!, parts.month!, parts.day!, parts.hour!, parts.minute!, parts.second!)
    }
}
