import Foundation
import MacalCore
import MacalMIME
import Testing

@Suite struct PerformanceTests {
    /// ~20 MB: a text/html alternative plus two binary attachments of ~7.3 MB each, base64
    /// in 76-character lines as real clients send them.
    static func largeMessage() -> (raw: Data, attachmentSize: Int, lastAttachment: Data) {
        let attachmentSize = 7_300_000
        // Deterministic noise, so base64 output has no structure the parser could profit from.
        let first = Data((0..<attachmentSize).map { UInt8(truncatingIfNeeded: ($0 &* 2_654_435_761) >> 13) })
        var second = first
        second.reverse()

        var text = """
        From: Sender <sender@example.org>
        To: Receiver <receiver@example.org>
        Subject: Large attachments
        Date: Tue, 5 Mar 2024 14:03:11 +0100
        Content-Type: multipart/mixed; boundary="big-outer"

        --big-outer
        Content-Type: multipart/alternative; boundary="big-inner"

        --big-inner
        Content-Type: text/plain; charset=utf-8

        Two big files attached.
        --big-inner
        Content-Type: text/html; charset=utf-8

        <p>Two big files attached.</p>
        --big-inner--

        """
        for (index, data) in [first, second].enumerated() {
            text += """
            --big-outer
            Content-Type: application/octet-stream; name="file\(index).bin"
            Content-Disposition: attachment; filename="file\(index).bin"
            Content-Transfer-Encoding: base64

            \(data.base64EncodedString(options: [.lineLength76Characters, .endLineWithLineFeed]))

            """
        }
        text += "--big-outer--\n"
        return (crlf(text), attachmentSize, second)
    }

    @Test func parsesTwentyMegabytesQuickly() throws {
        let (raw, attachmentSize, lastAttachment) = Self.largeMessage()
        #expect(raw.count > 19_000_000)

        let clock = ContinuousClock()
        var message: ParsedMessage?
        let elapsed = try clock.measure {
            message = try MIMEParser.parse(raw)
        }
        let parsed = try #require(message)
        #expect(parsed.content.plainText == "Two big files attached.")
        #expect(parsed.content.html == "<p>Two big files attached.</p>")
        #expect(parsed.content.attachments.map(\.size) == [attachmentSize, attachmentSize])
        #expect(parsed.content.attachments.map(\.filename) == ["file0.bin", "file1.bin"])

        #if DEBUG
        let limit = Duration.seconds(5)
        #else
        let limit = Duration.milliseconds(500)
        #endif
        #expect(elapsed < limit, "parse took \(elapsed)")

        var decoded = Data()
        let decodeElapsed = try clock.measure {
            decoded = try MIMEParser.attachmentData(raw, index: 1)
        }
        #expect(decoded == lastAttachment)
        #expect(decodeElapsed < limit * 2, "attachment decode took \(decodeElapsed)")
    }
}
