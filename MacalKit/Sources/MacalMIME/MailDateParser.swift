import Foundation

/// Lenient date parsing for mail headers: RFC 5322 dates including the obsolete syntax
/// (two- and three-digit years, named and military zones, comments, missing seconds or
/// zone), plus forms seen in the wild (asctime, IMAP INTERNALDATE, ISO 8601, "GMT+0100").
public enum MailDateParser {
    public static func parse(_ value: String) -> Date? {
        var cleaned = ""
        var depth = 0
        for character in value {
            switch character {
            case "(": depth += 1
            case ")": depth = max(0, depth - 1)
            case ",": if depth == 0 { cleaned.append(" ") }
            default: if depth == 0 { cleaned.append(character) }
            }
        }

        var fields = Fields()
        for token in cleaned.split(whereSeparator: \.isWhitespace) {
            fields.consume(token.lowercased())
        }
        return fields.date()
    }

    private struct Fields {
        var day: Int?
        var month: Int?
        var year: Int?
        var hour = 0
        var minute = 0
        var second = 0
        var hasTime = false
        var offset: Int?
        var meridiem: String?

        mutating func consume(_ token: String) {
            guard let first = token.unicodeScalars.first else { return }
            if CharacterSet.decimalDigits.contains(first) {
                if token.count > 10, Array(token)[10] == "t" {
                    // ISO 8601: 2024-03-05t10:00:00+01:00
                    consume(String(token.prefix(10)))
                    consume(String(token.dropFirst(11)))
                } else if token.contains(":") {
                    parseTime(token)
                } else if token.contains("-") || token.contains("/") || token.contains(".") {
                    parseDate(token)
                } else if let number = Int(token) {
                    assignNumber(number, digits: token.count)
                }
            } else if first == "+" || first == "-" {
                if offset == nil { offset = Self.numericOffset(token) }
            } else if let month = Self.month(token) {
                if self.month == nil { self.month = month }
            } else if token == "am" || token == "pm" {
                meridiem = token
            } else if Self.weekdays.contains(where: { token.hasPrefix($0) }) {
                return
            } else if offset == nil {
                offset = Self.namedOffset(token)
            }
        }

        private mutating func assignNumber(_ number: Int, digits: Int) {
            if day == nil, digits <= 2, (1...31).contains(number) {
                day = number
            } else if year == nil {
                year = number
            } else if day == nil, (1...31).contains(number) {
                day = number
            }
        }

        /// "2024-03-05", "05-Mar-2024", "5.3.2024", "03/05/2024".
        private mutating func parseDate(_ token: String) {
            let parts = token.split(whereSeparator: { $0 == "-" || $0 == "/" || $0 == "." }).map(String.init)
            guard parts.count == 3 else { return }
            if parts[0].count == 4, let y = Int(parts[0]), let m = Int(parts[1]), let d = Int(parts[2]) {
                year = y; month = m; day = d
            } else if let d = Int(parts[0]), let m = Self.month(parts[1]) ?? Int(parts[1]), let y = Int(parts[2]) {
                day = d; month = m; year = y
            }
        }

        /// "10:00", "10:00:00", "10:00:00.123", optionally with an attached zone ("z", "+0100").
        private mutating func parseTime(_ token: String) {
            var timePart = Substring(token)
            if let zoneStart = token.dropFirst().firstIndex(where: { $0 == "+" || $0 == "-" }) {
                timePart = token[..<zoneStart]
                if offset == nil { offset = Self.numericOffset(String(token[zoneStart...])) }
            } else if token.hasSuffix("z") {
                timePart = token.dropLast()
                if offset == nil { offset = 0 }
            }
            let components = timePart.split(separator: ":")
            guard components.count >= 2, let h = Int(components[0]), let m = Int(components[1]) else { return }
            hour = h
            minute = m
            if components.count > 2, let s = Double(components[2]) { second = Int(s) }
            hasTime = true
        }

        func date() -> Date? {
            guard let day, let month, var year else { return nil }
            if year < 50 { year += 2000 } else if year < 1000 { year += 1900 }
            var hour = hour
            if meridiem == "pm", hour < 12 { hour += 12 }
            if meridiem == "am", hour == 12 { hour = 0 }
            guard (1...12).contains(month), (1...31).contains(day),
                  (0...24).contains(hour), (0...59).contains(minute), (0...60).contains(second) else { return nil }
            let days = Self.daysFromCivil(year: year, month: month, day: day)
            let seconds = days * 86_400 + hour * 3_600 + minute * 60 + min(second, 59) - (offset ?? 0)
            return Date(timeIntervalSince1970: TimeInterval(seconds))
        }

        private static let months = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]
        private static let weekdays = ["mon", "tue", "wed", "thu", "fri", "sat", "sun"]

        static func month(_ token: String) -> Int? {
            guard token.count >= 3, token.allSatisfy(\.isLetter) else { return nil }
            let prefix = String(token.prefix(3))
            guard let index = months.firstIndex(of: prefix) else { return nil }
            return index + 1
        }

        /// "+0100", "-05:00", "+01", "+1".
        static func numericOffset(_ token: String) -> Int? {
            guard let sign = token.first, sign == "+" || sign == "-" else { return nil }
            let digits = token.dropFirst().filter { $0 != ":" }
            guard !digits.isEmpty, digits.allSatisfy(\.isASCII), let number = Int(digits) else { return nil }
            let hours: Int
            let minutes: Int
            if digits.count <= 2 {
                hours = number
                minutes = 0
            } else {
                hours = number / 100
                minutes = number % 100
            }
            guard hours <= 23, minutes <= 59 else { return nil }
            let seconds = hours * 3_600 + minutes * 60
            return sign == "-" ? -seconds : seconds
        }

        static func namedOffset(_ token: String) -> Int? {
            // "gmt+0100", "utc-05:00"
            if let signIndex = token.firstIndex(where: { $0 == "+" || $0 == "-" }) {
                let name = token[..<signIndex]
                guard name == "gmt" || name == "utc" || name == "ut" else { return nil }
                return numericOffset(String(token[signIndex...]))
            }
            let hours: Int? = switch token {
            case "ut", "utc", "gmt", "z", "wet": 0
            case "est": -5
            case "edt": -4
            case "cst": -6
            case "cdt": -5
            case "mst": -7
            case "mdt": -6
            case "pst": -8
            case "pdt": -7
            case "cet", "met", "bst", "west", "mez": 1
            case "cest", "mest", "eet", "mesz": 2
            case "eest", "msk": 3
            case "jst", "kst": 9
            case "aest": 10
            case "aedt": 11
            default: nil
            }
            if let hours { return hours * 3_600 }
            // Military zones are ambiguous in practice; RFC 5322 says to treat them as -0000.
            if token.count == 1, token.first?.isLetter == true { return 0 }
            return nil
        }

        /// Days since 1970-01-01 for a proleptic Gregorian date (Howard Hinnant's algorithm).
        static func daysFromCivil(year: Int, month: Int, day: Int) -> Int {
            let y = month <= 2 ? year - 1 : year
            let era = (y >= 0 ? y : y - 399) / 400
            let yearOfEra = y - era * 400
            let shiftedMonth = (month + 9) % 12
            let dayOfYear = (153 * shiftedMonth + 2) / 5 + day - 1
            let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
            return era * 146_097 + dayOfEra - 719_468
        }
    }
}
