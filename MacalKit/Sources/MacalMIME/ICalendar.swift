import Foundation

// A small RFC 5545 reader for invitations: content lines, components, and the VEVENT
// properties a mail client shows and answers. Values are kept raw (still escaped) next to
// their decoded form, so a reply can echo UID, RECURRENCE-ID, DTSTART and ORGANIZER
// exactly as the organizer wrote them.

/// One content line: `NAME;PARAM=value,"quoted":value`.
public struct ICalProperty: Sendable, Hashable {
    /// Uppercased.
    public var name: String
    /// Parameter names uppercased; values unquoted with RFC 6868 ^-escapes decoded.
    public var parameters: [(name: String, values: [String])]
    /// The value as written (text escapes not decoded).
    public var rawValue: String

    public init(name: String, parameters: [(name: String, values: [String])] = [], rawValue: String) {
        self.name = name.uppercased()
        self.parameters = parameters.map { ($0.name.uppercased(), $0.values) }
        self.rawValue = rawValue
    }

    /// The first value of a parameter.
    public func parameter(_ name: String) -> String? {
        let wanted = name.uppercased()
        return parameters.first { $0.name == wanted }?.values.first
    }

    /// The value with TEXT escapes (`\\`, `\;`, `\,`, `\n`) decoded.
    public var text: String { ICalText.unescape(rawValue) }

    public static func == (lhs: ICalProperty, rhs: ICalProperty) -> Bool {
        lhs.name == rhs.name && lhs.rawValue == rhs.rawValue
            && lhs.parameters.map(\.name) == rhs.parameters.map(\.name)
            && lhs.parameters.map(\.values) == rhs.parameters.map(\.values)
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(name)
        hasher.combine(rawValue)
        for parameter in parameters {
            hasher.combine(parameter.name)
            hasher.combine(parameter.values)
        }
    }

    /// The content line, unfolded. Parameter values are quoted when they need it.
    public var contentLine: String {
        var line = name
        for parameter in parameters {
            line += ";" + parameter.name + "=" + parameter.values.map(ICalText.parameterValue).joined(separator: ",")
        }
        return line + ":" + rawValue
    }
}

/// BEGIN:NAME … END:NAME.
public struct ICalComponent: Sendable, Hashable {
    /// Uppercased.
    public var name: String
    public var properties: [ICalProperty]
    public var components: [ICalComponent]

    public init(name: String, properties: [ICalProperty] = [], components: [ICalComponent] = []) {
        self.name = name.uppercased()
        self.properties = properties
        self.components = components
    }

    public func property(_ name: String) -> ICalProperty? {
        let wanted = name.uppercased()
        return properties.first { $0.name == wanted }
    }

    public func properties(_ name: String) -> [ICalProperty] {
        let wanted = name.uppercased()
        return properties.filter { $0.name == wanted }
    }

    public func components(_ name: String) -> [ICalComponent] {
        let wanted = name.uppercased()
        return components.filter { $0.name == wanted }
    }

    /// The component as content lines (unfolded), BEGIN to END.
    public var contentLines: [String] {
        ["BEGIN:\(name)"] + properties.map(\.contentLine) + components.flatMap(\.contentLines) + ["END:\(name)"]
    }
}

// MARK: - Dates

/// A DATE or DATE-TIME value.
public enum ICalDateValue: Sendable, Hashable {
    public enum Zone: Sendable, Hashable {
        /// Ends in "Z".
        case utc
        /// No zone: the same wall-clock time wherever the reader is.
        case floating
        /// A TZID parameter, as written.
        case tzid(String)
    }

    case date(year: Int, month: Int, day: Int)
    case dateTime(year: Int, month: Int, day: Int, hour: Int, minute: Int, second: Int, zone: Zone)

    /// Parses `20261209` or `20261209T150000` / `…Z`. `tzid` applies to a date-time without Z.
    public init?(_ raw: String, tzid: String? = nil, valueType: String? = nil) {
        let value = raw.trimmingCharacters(in: .whitespaces)
        let digits = Array(value.utf8)
        func number(_ range: Range<Int>) -> Int? {
            guard range.upperBound <= digits.count else { return nil }
            var result = 0
            for byte in digits[range] {
                guard byte >= 0x30, byte <= 0x39 else { return nil }
                result = result * 10 + Int(byte - 0x30)
            }
            return result
        }
        guard let year = number(0..<4), let month = number(4..<6), let day = number(6..<8),
              (1...12).contains(month), (1...31).contains(day) else { return nil }
        if digits.count == 8 || valueType?.uppercased() == "DATE" {
            self = .date(year: year, month: month, day: day)
            return
        }
        guard digits.count >= 15, digits[8] == UInt8(ascii: "T"),
              let hour = number(9..<11), let minute = number(11..<13), let second = number(13..<15),
              hour <= 24, minute <= 59, second <= 60 else { return nil }
        let zone: Zone
        if digits.count > 15, digits[15] == UInt8(ascii: "Z") || digits[15] == UInt8(ascii: "z") {
            zone = .utc
        } else if let tzid, !tzid.isEmpty {
            zone = .tzid(tzid)
        } else {
            zone = .floating
        }
        self = .dateTime(year: year, month: month, day: day, hour: hour, minute: minute, second: min(second, 59), zone: zone)
    }

    public var isDate: Bool {
        if case .date = self { return true }
        return false
    }

    var components: DateComponents {
        switch self {
        case .date(let year, let month, let day):
            DateComponents(year: year, month: month, day: day, hour: 0, minute: 0, second: 0)
        case .dateTime(let year, let month, let day, let hour, let minute, let second, _):
            DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second)
        }
    }
}

/// A date property (DTSTART, DTEND, RECURRENCE-ID) with its raw form.
public struct ICalDateProperty: Sendable, Hashable {
    public var property: ICalProperty
    public var value: ICalDateValue

    public init?(_ property: ICalProperty?) {
        guard let property,
              let value = ICalDateValue(property.rawValue, tzid: property.parameter("TZID"), valueType: property.parameter("VALUE"))
        else { return nil }
        self.property = property
        self.value = value
    }
}

// MARK: - People

public struct ICalAddress: Sendable, Hashable {
    /// The address without "mailto:".
    public var address: String
    /// CN, if given.
    public var name: String?

    public init(address: String, name: String?) {
        self.address = address
        self.name = name
    }

    init?(_ property: ICalProperty) {
        var value = property.text.trimmingCharacters(in: .whitespaces)
        if value.lowercased().hasPrefix("mailto:") { value = String(value.dropFirst(7)) }
        value = value.removingPercentEncoding ?? value
        let name = property.parameter("CN")?.trimmingCharacters(in: .whitespaces)
        guard !value.isEmpty else { return nil }
        self.address = value
        self.name = name.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// The name, or the address when there is none.
    public var displayName: String { name ?? address }
}

public enum ICalParticipationStatus: String, Sendable, Hashable, Codable, CaseIterable {
    case needsAction = "NEEDS-ACTION"
    case accepted = "ACCEPTED"
    case declined = "DECLINED"
    case tentative = "TENTATIVE"
    case delegated = "DELEGATED"
}

public struct ICalAttendee: Sendable, Hashable {
    public var address: ICalAddress
    /// PARTSTAT; nil when missing or unknown.
    public var status: ICalParticipationStatus?
    /// ROLE, uppercased: REQ-PARTICIPANT (the default), OPT-PARTICIPANT, CHAIR, NON-PARTICIPANT.
    public var role: String
    /// RSVP=TRUE: the organizer asks for an answer.
    public var rsvp: Bool
    /// CUTYPE, uppercased: INDIVIDUAL (the default), GROUP, RESOURCE, ROOM.
    public var userType: String

    init?(_ property: ICalProperty) {
        guard let address = ICalAddress(property) else { return nil }
        self.address = address
        status = property.parameter("PARTSTAT").flatMap { ICalParticipationStatus(rawValue: $0.uppercased()) }
        role = property.parameter("ROLE")?.uppercased() ?? "REQ-PARTICIPANT"
        rsvp = property.parameter("RSVP")?.uppercased() == "TRUE"
        userType = property.parameter("CUTYPE")?.uppercased() ?? "INDIVIDUAL"
    }

    public var isOptional: Bool { role == "OPT-PARTICIPANT" }
}

// MARK: - Event

public struct ICalEvent: Sendable, Hashable {
    /// The VEVENT as parsed, for echoing properties verbatim.
    public var component: ICalComponent

    public var uid: String
    public var sequence: Int
    public var recurrenceID: ICalDateProperty?
    public var start: ICalDateProperty?
    public var end: ICalDateProperty?
    /// DURATION in seconds, when given instead of DTEND.
    public var duration: TimeInterval?
    public var summary: String?
    public var location: String?
    public var description: String?
    public var url: URL?
    public var organizer: ICalAddress?
    public var attendees: [ICalAttendee]
    /// The RRULE value as written, e.g. "FREQ=WEEKLY;BYDAY=TU".
    public var rrule: String?
    /// STATUS, uppercased: TENTATIVE, CONFIRMED, CANCELLED.
    public var status: String?

    init?(_ component: ICalComponent) {
        guard component.name == "VEVENT" else { return nil }
        self.component = component
        uid = component.property("UID")?.rawValue.trimmingCharacters(in: .whitespaces) ?? ""
        sequence = component.property("SEQUENCE").flatMap { Int($0.rawValue.trimmingCharacters(in: .whitespaces)) } ?? 0
        recurrenceID = ICalDateProperty(component.property("RECURRENCE-ID"))
        start = ICalDateProperty(component.property("DTSTART"))
        end = ICalDateProperty(component.property("DTEND"))
        duration = component.property("DURATION").flatMap { ICalDuration.seconds($0.rawValue) }
        summary = component.property("SUMMARY")?.text.nonBlank
        location = component.property("LOCATION")?.text.nonBlank
        description = component.property("DESCRIPTION")?.text.nonBlank
        url = component.property("URL").flatMap { URL(string: $0.rawValue.trimmingCharacters(in: .whitespaces)) }
        organizer = component.property("ORGANIZER").flatMap(ICalAddress.init)
        attendees = component.properties("ATTENDEE").compactMap(ICalAttendee.init)
        rrule = component.property("RRULE")?.rawValue.nonBlank
        status = component.property("STATUS")?.rawValue.trimmingCharacters(in: .whitespaces).uppercased().nonBlank
    }

    /// The attendee entry for one of `addresses` (case-insensitive), if the invite lists one.
    public func attendee(matching addresses: [String]) -> ICalAttendee? {
        let wanted = Set(addresses.map { $0.lowercased() })
        return attendees.first { wanted.contains($0.address.address.lowercased()) }
    }

    public var isAllDay: Bool { start?.value.isDate ?? false }
}

// MARK: - Calendar

/// A parsed VCALENDAR object.
public struct ICalendar: Sendable, Hashable {
    public var root: ICalComponent
    /// METHOD, uppercased (REQUEST, CANCEL, REPLY, PUBLISH, …), nil when absent.
    public var method: String?
    public var events: [ICalEvent]
    /// VTIMEZONE components by TZID, for zones that are not IANA or Windows names.
    public var timeZones: [String: ICalComponent]

    public init?(root: ICalComponent) {
        guard root.name == "VCALENDAR" else { return nil }
        self.root = root
        method = root.property("METHOD")?.rawValue.trimmingCharacters(in: .whitespaces).uppercased().nonBlank
        events = root.components("VEVENT").compactMap(ICalEvent.init)
        var zones: [String: ICalComponent] = [:]
        for zone in root.components("VTIMEZONE") {
            if let id = zone.property("TZID")?.rawValue.trimmingCharacters(in: .whitespaces), !id.isEmpty {
                zones[id] = zone
            }
        }
        timeZones = zones
    }

    /// The first VCALENDAR in `data` (UTF-8; Latin-1 when that fails), or nil.
    public static func parse(_ data: Data) -> ICalendar? {
        let unfolded = ICalLexer.unfold([UInt8](data))
        let text = String(bytes: unfolded, encoding: .utf8)
            ?? String(bytes: unfolded, encoding: .isoLatin1)
            ?? String(decoding: unfolded, as: UTF8.self)
        return parseUnfolded(text)
    }

    public static func parse(_ text: String) -> ICalendar? {
        parse(Data(text.utf8))
    }

    private static func parseUnfolded(_ text: String) -> ICalendar? {
        var stack: [ICalComponent] = []
        var finished: ICalComponent?
        for line in text.split(omittingEmptySubsequences: true, whereSeparator: { $0 == "\n" || $0 == "\r\n" || $0 == "\r" }) {
            guard let property = ICalLexer.contentLine(String(line)) else { continue }
            switch property.name {
            case "BEGIN":
                stack.append(ICalComponent(name: property.rawValue.trimmingCharacters(in: .whitespaces)))
            case "END":
                guard let component = stack.popLast() else { continue }
                if stack.isEmpty {
                    if component.name == "VCALENDAR" { finished = component }
                } else {
                    stack[stack.count - 1].components.append(component)
                }
            default:
                if !stack.isEmpty { stack[stack.count - 1].properties.append(property) }
            }
            if finished != nil { break }
        }
        // A missing END (truncated part) still yields what was read.
        if finished == nil, !stack.isEmpty {
            while stack.count > 1 {
                let last = stack.removeLast()
                stack[stack.count - 1].components.append(last)
            }
            if stack[0].name == "VCALENDAR" { finished = stack[0] }
        }
        return finished.flatMap(ICalendar.init(root:))
    }

    /// The event a card shows: the first VEVENT without RECURRENCE-ID, else the first one.
    public var primaryEvent: ICalEvent? {
        events.first { $0.recurrenceID == nil } ?? events.first
    }
}

// MARK: - Lexing

enum ICalLexer {
    /// Removes line folds (CRLF or LF followed by one space or tab) on bytes, so a UTF-8
    /// sequence split across a fold comes back whole.
    static func unfold(_ bytes: [UInt8]) -> [UInt8] {
        var output: [UInt8] = []
        output.reserveCapacity(bytes.count)
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            if byte == 0x0D, index + 2 < bytes.count, bytes[index + 1] == 0x0A, bytes[index + 2] == 0x20 || bytes[index + 2] == 0x09 {
                index += 3
                continue
            }
            if byte == 0x0A, index + 1 < bytes.count, bytes[index + 1] == 0x20 || bytes[index + 1] == 0x09 {
                index += 2
                continue
            }
            output.append(byte)
            index += 1
        }
        return output
    }

    /// One unfolded content line, or nil when it has no name or no colon.
    static func contentLine(_ line: String) -> ICalProperty? {
        let scalars = Array(line.unicodeScalars)
        var index = 0
        var name = ""
        while index < scalars.count, scalars[index] != ";", scalars[index] != ":" {
            name.unicodeScalars.append(scalars[index])
            index += 1
        }
        name = name.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, index < scalars.count else { return nil }

        var parameters: [(name: String, values: [String])] = []
        while index < scalars.count, scalars[index] == ";" {
            index += 1
            var parameterName = ""
            while index < scalars.count, scalars[index] != "=", scalars[index] != ";", scalars[index] != ":" {
                parameterName.unicodeScalars.append(scalars[index])
                index += 1
            }
            var values: [String] = []
            if index < scalars.count, scalars[index] == "=" {
                index += 1
                while true {
                    var value = ""
                    if index < scalars.count, scalars[index] == "\"" {
                        index += 1
                        while index < scalars.count, scalars[index] != "\"" {
                            value.unicodeScalars.append(scalars[index])
                            index += 1
                        }
                        if index < scalars.count { index += 1 }
                    }
                    while index < scalars.count, scalars[index] != ",", scalars[index] != ";", scalars[index] != ":" {
                        value.unicodeScalars.append(scalars[index])
                        index += 1
                    }
                    values.append(decodeCaret(value))
                    guard index < scalars.count, scalars[index] == "," else { break }
                    index += 1
                }
            }
            let trimmed = parameterName.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty { parameters.append((trimmed, values)) }
        }
        guard index < scalars.count, scalars[index] == ":" else { return nil }
        var value = ""
        value.unicodeScalars.append(contentsOf: scalars[(index + 1)...])
        return ICalProperty(name: name, parameters: parameters, rawValue: value)
    }

    /// RFC 6868: ^n newline, ^' double quote, ^^ caret.
    static func decodeCaret(_ value: String) -> String {
        guard value.contains("^") else { return value }
        var output = ""
        var iterator = value.makeIterator()
        while let character = iterator.next() {
            guard character == "^" else { output.append(character); continue }
            switch iterator.next() {
            case "n", "N": output.append("\n")
            case "'": output.append("\"")
            case "^": output.append("^")
            case let other?: output.append("^"); output.append(other)
            case nil: output.append("^")
            }
        }
        return output
    }
}

enum ICalText {
    static func unescape(_ value: String) -> String {
        guard value.contains("\\") else { return value }
        var output = ""
        var iterator = value.makeIterator()
        while let character = iterator.next() {
            guard character == "\\" else { output.append(character); continue }
            switch iterator.next() {
            case "n", "N": output.append("\n")
            case let other?: output.append(other)
            case nil: output.append("\\")
            }
        }
        return output
    }

    static func escape(_ value: String) -> String {
        var output = ""
        for character in value {
            switch character {
            case "\\": output += "\\\\"
            case ";": output += "\\;"
            case ",": output += "\\,"
            case "\n", "\r\n": output += "\\n"
            case "\r": break
            default: output.append(character)
            }
        }
        return output
    }

    /// A parameter value, quoted when it holds `:`, `;` or `,`; double quotes become single
    /// quotes (RFC 5545 allows none inside a parameter value).
    static func parameterValue(_ value: String) -> String {
        let cleaned = value.replacingOccurrences(of: "\"", with: "'")
            .replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\n", with: " ")
        return cleaned.contains(where: { $0 == ":" || $0 == ";" || $0 == "," }) ? "\"\(cleaned)\"" : cleaned
    }

    /// Folds a content line at 75 octets without splitting a UTF-8 sequence; continuation
    /// lines start with one space. Lines joined with CRLF.
    static func fold(_ line: String) -> String {
        var lines: [String] = []
        var current = ""
        var currentOctets = 0
        for character in line {
            let octets = String(character).utf8.count
            let limit = lines.isEmpty ? 75 : 74
            if currentOctets + octets > limit {
                lines.append(current)
                current = ""
                currentOctets = 0
            }
            current.append(character)
            currentOctets += octets
        }
        lines.append(current)
        return lines.enumerated().map { $0.offset == 0 ? $0.element : " " + $0.element }.joined(separator: "\r\n")
    }
}

enum ICalDuration {
    /// RFC 5545 DURATION ("PT1H30M", "P1D", "-PT15M", "P2W") in seconds.
    static func seconds(_ raw: String) -> TimeInterval? {
        var text = Substring(raw.trimmingCharacters(in: .whitespaces).uppercased())
        var sign: Double = 1
        if text.hasPrefix("-") { sign = -1; text = text.dropFirst() } else if text.hasPrefix("+") { text = text.dropFirst() }
        guard text.hasPrefix("P") else { return nil }
        text = text.dropFirst()
        var total: Double = 0
        var number = ""
        var inTime = false
        var sawUnit = false
        for character in text {
            if character == "T" { inTime = true; continue }
            if character.isASCII, character.isNumber { number.append(character); continue }
            guard let value = Double(number) else { return nil }
            number = ""
            sawUnit = true
            switch (character, inTime) {
            case ("W", false): total += value * 604_800
            case ("D", false): total += value * 86_400
            case ("H", true): total += value * 3600
            case ("M", true): total += value * 60
            case ("S", true): total += value
            default: return nil
            }
        }
        guard sawUnit, number.isEmpty else { return nil }
        return sign * total
    }
}

extension String {
    var nonBlank: String? {
        trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : self
    }
}
