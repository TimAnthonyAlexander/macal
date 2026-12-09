import Foundation
import MacalCore

/// One header field, in the order it appeared.
public struct HeaderField: Sendable, Hashable {
    /// The field name as written, e.g. "Content-Type".
    public let name: String
    /// The unfolded value with RFC 2047 encoded-words still encoded. Use this for
    /// structured fields (addresses, parameters, message IDs).
    public let rawValue: String
    /// The unfolded value with encoded-words decoded, for display.
    public let value: String

    let key: String

    public init(name: String, rawValue: String) {
        self.name = name
        self.rawValue = rawValue
        self.value = HeaderDecoding.decodeEncodedWords(rawValue)
        self.key = name.lowercased()
    }
}

/// Header fields of a message or body part. Ordered; lookups ignore case and a name may
/// occur several times.
public struct MessageHeaders: Sendable, Hashable, RandomAccessCollection {
    public let fields: [HeaderField]

    public init(_ fields: [HeaderField]) {
        self.fields = fields
    }

    public var startIndex: Int { fields.startIndex }
    public var endIndex: Int { fields.endIndex }
    public subscript(position: Int) -> HeaderField { fields[position] }

    /// The decoded value of the first field with this name.
    public subscript(name: String) -> String? {
        let key = name.lowercased()
        return fields.first { $0.key == key }?.value
    }

    /// Decoded values of every field with this name, in order.
    public func values(_ name: String) -> [String] {
        let key = name.lowercased()
        return fields.filter { $0.key == key }.map(\.value)
    }

    /// The raw (unfolded, not RFC 2047 decoded) value of the first field with this name.
    public func rawValue(_ name: String) -> String? {
        let key = name.lowercased()
        return fields.first { $0.key == key }?.rawValue
    }

    /// Raw values of every field with this name, in order.
    public func rawValues(_ name: String) -> [String] {
        let key = name.lowercased()
        return fields.filter { $0.key == key }.map(\.rawValue)
    }
}

enum HeaderParser {
    /// Parses the header block starting at `range.lowerBound`. The block ends at the first
    /// empty line (which is consumed) or at the first line that is neither a field nor a
    /// continuation (which then starts the body).
    static func parse(_ bytes: [UInt8], in range: Range<Int>, skipMboxLine: Bool = false) -> (headers: MessageHeaders, bodyStart: Int) {
        var fields: [HeaderField] = []
        var name: ArraySlice<UInt8>?
        var value: [UInt8] = []
        var i = range.lowerBound
        let end = range.upperBound
        var bodyStart = end
        var isFirstLine = true

        func flush() {
            guard let currentName = name else { return }
            var start = 0
            var stop = value.count
            while start < stop, value[start] == 0x20 || value[start] == 0x09 { start += 1 }
            while stop > start, value[stop - 1] == 0x20 || value[stop - 1] == 0x09 { stop -= 1 }
            let rawValue = decodeHeaderBytes(value[start..<stop])
            fields.append(HeaderField(name: String(decoding: currentName, as: UTF8.self), rawValue: rawValue))
            name = nil
            value = []
        }

        while i < end {
            var lineFeed = i
            while lineFeed < end, bytes[lineFeed] != 0x0A { lineFeed += 1 }
            var contentEnd = lineFeed
            if contentEnd > i, bytes[contentEnd - 1] == 0x0D { contentEnd -= 1 }
            let next = lineFeed < end ? lineFeed + 1 : end

            if contentEnd == i {
                bodyStart = next
                break
            }
            if isFirstLine, skipMboxLine, startsWithMboxFrom(bytes, at: i, end: contentEnd) {
                isFirstLine = false
                i = next
                continue
            }
            isFirstLine = false

            let first = bytes[i]
            if first == 0x20 || first == 0x09 {
                if name != nil {
                    // Unfolding keeps the leading whitespace of the continuation line.
                    value.append(contentsOf: bytes[i..<contentEnd])
                }
                i = next
                continue
            }

            var nameEnd = i
            while nameEnd < contentEnd, bytes[nameEnd] != 0x3A, bytes[nameEnd] > 0x20, bytes[nameEnd] < 0x7F {
                nameEnd += 1
            }
            var colon = nameEnd
            while colon < contentEnd, bytes[colon] == 0x20 || bytes[colon] == 0x09 { colon += 1 }
            if nameEnd > i, colon < contentEnd, bytes[colon] == 0x3A {
                flush()
                name = bytes[i..<nameEnd]
                value = Array(bytes[(colon + 1)..<contentEnd])
                i = next
                continue
            }

            bodyStart = i
            break
        }
        flush()
        return (MessageHeaders(fields), min(bodyStart, end))
    }

    private static func startsWithMboxFrom(_ bytes: [UInt8], at i: Int, end: Int) -> Bool {
        end - i >= 5 && bytes[i] == 0x46 && bytes[i + 1] == 0x72 && bytes[i + 2] == 0x6F
            && bytes[i + 3] == 0x6D && bytes[i + 4] == 0x20
    }

    private static func decodeHeaderBytes(_ bytes: ArraySlice<UInt8>) -> String {
        if bytes.allSatisfy({ $0 < 0x80 }) {
            return String(decoding: bytes, as: UTF8.self)
        }
        return HeaderDecoding.decodeHeaderBytes(Data(bytes))
    }
}

/// A parameterized header value such as Content-Type or Content-Disposition, with
/// RFC 2045 quoting and RFC 2231 continuations and charsets resolved.
struct ParameterizedValue {
    /// The lowercased main value, e.g. "text/plain" or "attachment".
    var value: String
    /// Lowercased parameter names to values. RFC 2231 values are decoded to text; plain
    /// values are unquoted but RFC 2047 encoded-words are left for the caller.
    var parameters: [String: String]

    init(_ raw: String) {
        let segments = Self.splitSegments(raw)
        value = (segments.first ?? "").trimmingCharacters(in: .whitespaces).lowercased()

        var plain: [String: String] = [:]
        var extended: [String: [(index: Int, encoded: Bool, value: String)]] = [:]
        for segment in segments.dropFirst() {
            guard let equals = segment.firstIndex(of: "=") else { continue }
            let name = segment[..<equals].trimmingCharacters(in: .whitespaces).lowercased()
            guard !name.isEmpty else { continue }
            let value = Self.unquote(segment[segment.index(after: equals)...].trimmingCharacters(in: .whitespaces))

            if let star = name.firstIndex(of: "*") {
                let base = String(name[..<star])
                let rest = name[name.index(after: star)...]
                if rest.isEmpty {
                    extended[base, default: []].append((0, true, value))
                } else {
                    let encoded = rest.hasSuffix("*")
                    let digits = encoded ? rest.dropLast() : rest
                    guard let index = Int(digits) else { continue }
                    extended[base, default: []].append((index, encoded, value))
                }
            } else if plain[name] == nil {
                plain[name] = value
            }
        }

        for (name, pieces) in extended {
            var charset: String?
            var bytes: [UInt8] = []
            for (position, piece) in pieces.sorted(by: { $0.index < $1.index }).enumerated() {
                if piece.encoded {
                    var text = Substring(piece.value)
                    if position == 0 {
                        let parts = text.split(separator: "'", maxSplits: 2, omittingEmptySubsequences: false)
                        if parts.count == 3 {
                            charset = parts[0].isEmpty ? nil : String(parts[0])
                            text = parts[2]
                        }
                    }
                    bytes += Self.percentDecode(text)
                } else {
                    bytes += Array(piece.value.utf8)
                }
            }
            plain[name] = Charset.decode(bytes, charset: charset)
        }
        parameters = plain
    }

    /// Splits on ";" outside quoted strings.
    private static func splitSegments(_ raw: String) -> [String] {
        var segments: [String] = []
        var current = ""
        var inQuotes = false
        var escaped = false
        for character in raw {
            if escaped {
                current.append(character)
                escaped = false
            } else if inQuotes && character == "\\" {
                current.append(character)
                escaped = true
            } else if character == "\"" {
                current.append(character)
                inQuotes.toggle()
            } else if character == ";" && !inQuotes {
                segments.append(current)
                current = ""
            } else {
                current.append(character)
            }
        }
        segments.append(current)
        return segments
    }

    private static func unquote(_ value: String) -> String {
        guard value.hasPrefix("\"") else { return value }
        var result = ""
        var escaped = false
        for character in value.dropFirst() {
            if escaped {
                result.append(character)
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else if character == "\"" {
                break
            } else {
                result.append(character)
            }
        }
        return result
    }

    private static func percentDecode(_ text: Substring) -> [UInt8] {
        let bytes = Array(text.utf8)
        var output: [UInt8] = []
        output.reserveCapacity(bytes.count)
        var i = 0
        while i < bytes.count {
            if bytes[i] == 0x25, i + 2 < bytes.count,
               let high = TransferDecoder.hexValue(bytes[i + 1]), let low = TransferDecoder.hexValue(bytes[i + 2]) {
                output.append(high << 4 | low)
                i += 3
            } else {
                output.append(bytes[i])
                i += 1
            }
        }
        return output
    }
}
