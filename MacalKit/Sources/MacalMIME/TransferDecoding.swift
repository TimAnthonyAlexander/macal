import Foundation

/// Content-Transfer-Encoding of a part. Anything that is not base64 or quoted-printable
/// (7bit, 8bit, binary, unknown) is passed through unchanged.
enum TransferEncoding: Sendable {
    case identity
    case base64
    case quotedPrintable

    init(headerValue: String?) {
        switch headerValue?.trimmingCharacters(in: .whitespaces).lowercased() {
        case "base64": self = .base64
        case "quoted-printable": self = .quotedPrintable
        default: self = .identity
        }
    }
}

enum TransferDecoder {
    static func decode(_ bytes: [UInt8], range: Range<Int>, encoding: TransferEncoding) -> [UInt8] {
        switch encoding {
        case .identity: Array(bytes[range])
        case .base64: decodeBase64(bytes, range: range)
        case .quotedPrintable: decodeQuotedPrintable(bytes, range: range)
        }
    }

    /// The decoded byte count, without materializing base64 output.
    static func decodedSize(_ bytes: [UInt8], range: Range<Int>, encoding: TransferEncoding) -> Int {
        switch encoding {
        case .identity: range.count
        case .base64: base64DecodedSize(bytes, range: range)
        case .quotedPrintable: decodeQuotedPrintable(bytes, range: range).count
        }
    }

    // MARK: - Base64

    /// 0-63 for alphabet bytes, 0xFE for "=", 0xFF for everything else (skipped).
    private static let base64Table: [UInt8] = {
        var table = [UInt8](repeating: 0xFF, count: 256)
        for (index, byte) in Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".utf8).enumerated() {
            table[Int(byte)] = UInt8(index)
        }
        table[0x3D] = 0xFE
        return table
    }()

    /// Lenient: skips whitespace and junk; padding ends a group, after which decoding
    /// continues (some encoders concatenate separately padded chunks).
    static func decodeBase64(_ bytes: [UInt8], range: Range<Int>) -> [UInt8] {
        let capacity = range.count / 4 * 3 + 3
        return [UInt8](unsafeUninitializedCapacity: capacity) { output, initialized in
            var o = 0
            bytes.withUnsafeBufferPointer { input in
                base64Table.withUnsafeBufferPointer { table in
                    var accumulator: UInt32 = 0
                    var count = 0
                    for i in range {
                        let value = table[Int(input[i])]
                        if value < 64 {
                            accumulator = accumulator << 6 | UInt32(value)
                            count += 1
                            if count == 4 {
                                output[o] = UInt8(truncatingIfNeeded: accumulator >> 16)
                                output[o + 1] = UInt8(truncatingIfNeeded: accumulator >> 8)
                                output[o + 2] = UInt8(truncatingIfNeeded: accumulator)
                                o += 3
                                accumulator = 0
                                count = 0
                            }
                        } else if value == 0xFE {
                            flush(accumulator, count, into: output, at: &o)
                            accumulator = 0
                            count = 0
                        }
                    }
                    flush(accumulator, count, into: output, at: &o)
                }
            }
            initialized = o
        }
    }

    private static func flush(_ accumulator: UInt32, _ count: Int, into output: UnsafeMutableBufferPointer<UInt8>, at o: inout Int) {
        switch count {
        case 2:
            output[o] = UInt8(truncatingIfNeeded: accumulator >> 4)
            o += 1
        case 3:
            output[o] = UInt8(truncatingIfNeeded: accumulator >> 10)
            output[o + 1] = UInt8(truncatingIfNeeded: accumulator >> 2)
            o += 2
        default:
            break
        }
    }

    static func base64DecodedSize(_ bytes: [UInt8], range: Range<Int>) -> Int {
        bytes.withUnsafeBufferPointer { input in
            base64Table.withUnsafeBufferPointer { table in
                var size = 0
                var count = 0
                for i in range {
                    let value = table[Int(input[i])]
                    if value < 64 {
                        count += 1
                        if count == 4 {
                            size += 3
                            count = 0
                        }
                    } else if value == 0xFE {
                        size += count == 2 ? 1 : count == 3 ? 2 : 0
                        count = 0
                    }
                }
                return size + (count == 2 ? 1 : count == 3 ? 2 : 0)
            }
        }
    }

    // MARK: - Quoted-printable

    /// RFC 2045 section 6.7. Soft line breaks are removed, trailing whitespace on encoded
    /// lines is dropped, and an "=" that starts no valid escape is kept literally.
    static func decodeQuotedPrintable(_ bytes: [UInt8], range: Range<Int>) -> [UInt8] {
        var output: [UInt8] = []
        output.reserveCapacity(range.count)
        // Output index before which whitespace came from an escape and must be kept.
        var protectedEnd = 0
        var i = range.lowerBound
        let end = range.upperBound
        while i < end {
            let byte = bytes[i]
            if byte == 0x3D {
                if i + 2 < end, let high = hexValue(bytes[i + 1]), let low = hexValue(bytes[i + 2]) {
                    output.append(high << 4 | low)
                    protectedEnd = output.count
                    i += 3
                    continue
                }
                // Soft line break: "=" then optional whitespace then a line break or the end.
                var j = i + 1
                while j < end, bytes[j] == 0x20 || bytes[j] == 0x09 { j += 1 }
                if j >= end {
                    i = end
                    continue
                }
                if bytes[j] == 0x0A {
                    i = j + 1
                    continue
                }
                if bytes[j] == 0x0D {
                    i = j + 1 < end && bytes[j + 1] == 0x0A ? j + 2 : j + 1
                    continue
                }
                output.append(byte)
                i += 1
            } else if byte == 0x0D || byte == 0x0A {
                while output.count > protectedEnd, let last = output.last, last == 0x20 || last == 0x09 {
                    output.removeLast()
                }
                if byte == 0x0D, i + 1 < end, bytes[i + 1] == 0x0A {
                    output.append(0x0D)
                    output.append(0x0A)
                    i += 2
                } else {
                    output.append(byte)
                    i += 1
                }
                protectedEnd = output.count
            } else {
                output.append(byte)
                i += 1
            }
        }
        return output
    }

    static func hexValue(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30...0x39: byte - 0x30
        case 0x41...0x46: byte - 0x41 + 10
        case 0x61...0x66: byte - 0x61 + 10
        default: nil
        }
    }
}
