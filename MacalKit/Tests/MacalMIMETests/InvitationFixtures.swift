import Foundation

/// Invitations shaped like the ones Google Calendar, Exchange/Outlook and Apple Calendar send.
/// Addresses use reserved test domains.
enum InvitationFixtures {
    static let berlinZone = """
        BEGIN:VTIMEZONE
        TZID:Europe/Berlin
        X-LIC-LOCATION:Europe/Berlin
        BEGIN:DAYLIGHT
        TZOFFSETFROM:+0100
        TZOFFSETTO:+0200
        TZNAME:CEST
        DTSTART:19700329T020000
        RRULE:FREQ=YEARLY;BYMONTH=3;BYDAY=-1SU
        END:DAYLIGHT
        BEGIN:STANDARD
        TZOFFSETFROM:+0200
        TZOFFSETTO:+0100
        TZNAME:CET
        DTSTART:19701025T030000
        RRULE:FREQ=YEARLY;BYMONTH=10;BYDAY=-1SU
        END:STANDARD
        END:VTIMEZONE
        """

    /// Google Calendar: IANA TZID with a VTIMEZONE, folded ATTENDEE lines, X- properties.
    static func google(sequence: Int = 0, start: String = "20261215T150000", end: String = "20261215T160000",
                       location: String = "https://meet.google.com/abc-defg-hij", method: String = "REQUEST",
                       myStatus: String = "NEEDS-ACTION") -> String {
        """
        BEGIN:VCALENDAR
        PRODID:-//Google Inc//Google Calendar 70.9054//EN
        VERSION:2.0
        CALSCALE:GREGORIAN
        METHOD:\(method)
        \(berlinZone)
        BEGIN:VEVENT
        DTSTART;TZID=Europe/Berlin:\(start)
        DTEND;TZID=Europe/Berlin:\(end)
        DTSTAMP:20261209T120000Z
        ORGANIZER;CN=Anna Example:mailto:anna@example.com
        UID:7kukuqrfedlm2f9t2vr42q2vb4@google.com
        ATTENDEE;CUTYPE=INDIVIDUAL;ROLE=REQ-PARTICIPANT;PARTSTAT=ACCEPTED;RSVP=TRUE
         ;CN=Anna Example;X-NUM-GUESTS=0:mailto:anna@example.com
        ATTENDEE;CUTYPE=INDIVIDUAL;ROLE=REQ-PARTICIPANT;PARTSTAT=\(myStatus);RSVP=
         TRUE;CN=me@example.test;X-NUM-GUESTS=0:mailto:me@example.test
        ATTENDEE;CUTYPE=INDIVIDUAL;ROLE=OPT-PARTICIPANT;PARTSTAT=NEEDS-ACTION;RSVP=
         TRUE;CN=Ben Bauer;X-NUM-GUESTS=0:mailto:ben@example.org
        X-GOOGLE-CONFERENCE:https://meet.google.com/abc-defg-hij
        CREATED:20261209T115900Z
        DESCRIPTION:Agenda\\, notes and more\\nSecond line
        LAST-MODIFIED:20261209T120000Z
        LOCATION:\(location)
        SEQUENCE:\(sequence)
        STATUS:CONFIRMED
        SUMMARY:Planning sync
        TRANSP:OPAQUE
        END:VEVENT
        END:VCALENDAR
        """
    }

    static let outlookUID = "040000008200E00074C5B7101A82E00800000000A0B1C2D3E4F5D90100000000000000001000000"
        + "0F1E2D3C4B5A69788"

    /// Exchange: Windows TZID with a VTIMEZONE starting in 1601, RECURRENCE-ID for one
    /// occurrence, LANGUAGE parameters, a long UID that gets folded.
    static func outlook(sequence: Int = 2, start: String = "20270112T100000", end: String = "20270112T113000",
                        location: String = "Room 4.12", method: String = "REQUEST") -> String {
        """
        BEGIN:VCALENDAR
        METHOD:\(method)
        PRODID:Microsoft Exchange Server 2010
        VERSION:2.0
        BEGIN:VTIMEZONE
        TZID:W. Europe Standard Time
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
        ORGANIZER;CN=Bob Builder:mailto:bob@contoso.example
        ATTENDEE;ROLE=REQ-PARTICIPANT;PARTSTAT=NEEDS-ACTION;RSVP=TRUE;CN=Me Myself:
         mailto:Me@Example.test
        DESCRIPTION;LANGUAGE=en-US:Quarterly review\\n
        UID:\(outlookUID.prefix(60))
         \(outlookUID.dropFirst(60))
        RECURRENCE-ID;TZID=W. Europe Standard Time:20270112T090000
        SUMMARY;LANGUAGE=en-US:Quarterly review
        DTSTART;TZID=W. Europe Standard Time:\(start)
        DTEND;TZID=W. Europe Standard Time:\(end)
        CLASS:PUBLIC
        PRIORITY:5
        DTSTAMP:20261209T101500Z
        TRANSP:OPAQUE
        STATUS:CONFIRMED
        SEQUENCE:\(sequence)
        LOCATION;LANGUAGE=en-US:\(location)
        X-MICROSOFT-CDO-APPT-SEQUENCE:\(sequence)
        END:VEVENT
        END:VCALENDAR
        """
    }

    /// Apple Calendar (iCloud): quoted CN and EMAIL parameters, a weekly series, escaped comma.
    static let apple = """
        BEGIN:VCALENDAR
        VERSION:2.0
        PRODID:-//Apple Inc.//macOS 15.1//EN
        METHOD:REQUEST
        CALSCALE:GREGORIAN
        BEGIN:VTIMEZONE
        TZID:America/New_York
        BEGIN:DAYLIGHT
        TZOFFSETFROM:-0500
        RRULE:FREQ=YEARLY;BYMONTH=3;BYDAY=2SU
        DTSTART:20070311T020000
        TZNAME:EDT
        TZOFFSETTO:-0400
        END:DAYLIGHT
        BEGIN:STANDARD
        TZOFFSETFROM:-0400
        RRULE:FREQ=YEARLY;BYMONTH=11;BYDAY=1SU
        DTSTART:20071104T020000
        TZNAME:EST
        TZOFFSETTO:-0500
        END:STANDARD
        END:VTIMEZONE
        BEGIN:VEVENT
        ATTENDEE;CN="Carol Chen";CUTYPE=INDIVIDUAL;EMAIL="carol@icloud.example";PARTSTAT=ACCEPTED;ROLE=CHAIR:mailto:carol@icloud.example
        ATTENDEE;CN="me@example.test";CUTYPE=INDIVIDUAL;EMAIL="me@example.test";PARTSTAT=NEEDS-ACTION;RSVP=TRUE;ROLE=REQ-PARTICIPANT:mailto:me@example.test
        DTEND;TZID=America/New_York:20261216T110000
        TRANSP:OPAQUE
        ORGANIZER;CN="Carol Chen";EMAIL="carol@icloud.example":mailto:carol@icloud.example
        UID:3F1B2C4D-5E6F-4A7B-8C9D-0E1F2A3B4C5D
        DTSTAMP:20261209T140000Z
        LOCATION:Café Nero\\, 5th Ave
        SEQUENCE:0
        SUMMARY:Weekly 1:1
        DTSTART;TZID=America/New_York:20261216T100000
        CREATED:20261209T135900Z
        RRULE:FREQ=WEEKLY;BYDAY=WE;COUNT=6
        END:VEVENT
        END:VCALENDAR
        """

    /// CRLF line endings, as invitations arrive.
    static func crlf(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\n", with: "\r\n") + "\r\n"
    }

    /// A Google-style message: mixed { alternative { plain, html, text/calendar }, invite.ics }.
    static func googleMessage(_ calendar: String) -> Data {
        let base64 = Data(crlf(calendar).utf8).base64EncodedString(options: [.lineLength76Characters, .endLineWithCarriageReturn, .endLineWithLineFeed])
        return Data(crlf("""
            From: Anna Example <anna@example.com>
            To: me@example.test
            Subject: Invitation: Planning sync @ Tue Dec 15, 2026 3pm - 4pm (CET)
            Message-ID: <google-invite@example.com>
            Date: Wed, 09 Dec 2026 12:00:00 +0000
            MIME-Version: 1.0
            Content-Type: multipart/mixed; boundary="mixed"

            --mixed
            Content-Type: multipart/alternative; boundary="alt"

            --alt
            Content-Type: text/plain; charset="UTF-8"

            You have been invited to Planning sync.
            --alt
            Content-Type: text/html; charset="UTF-8"

            <p>You have been invited to Planning sync.</p>
            --alt
            Content-Type: text/calendar; charset="UTF-8"; method=REQUEST
            Content-Transfer-Encoding: base64

            \(base64)
            --alt--
            --mixed
            Content-Type: application/ics; name="invite.ics"
            Content-Disposition: attachment; filename="invite.ics"
            Content-Transfer-Encoding: base64

            \(base64)
            --mixed--
            """).utf8)
    }

    /// An Exchange-style message: alternative { plain, text/calendar (quoted-printable-free 8bit) }.
    static func outlookMessage(_ calendar: String) -> Data {
        Data(crlf("""
            From: Bob Builder <bob@contoso.example>
            To: Me Myself <me@example.test>
            Subject: Quarterly review
            Message-ID: <outlook-invite@contoso.example>
            Date: Wed, 09 Dec 2026 10:15:00 +0000
            MIME-Version: 1.0
            Content-Type: multipart/alternative; boundary="b1"

            --b1
            Content-Type: text/plain; charset="utf-8"

            Quarterly review
            --b1
            Content-Type: text/calendar; charset="utf-8"; method=REQUEST
            Content-Transfer-Encoding: 8bit

            \(calendar)
            --b1--
            """).utf8)
    }
}
