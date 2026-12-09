import Foundation
import MacalCore
import NIOIMAP
import Testing
@testable import MacalIMAP

/// Preview part selection from BODYSTRUCTURE and the partial fetches, against the scripted server.
@Suite(.serialized) struct PreviewFetchTests {
    static let caps = "IMAP4rev1 IDLE UIDPLUS"

    /// The UIDs of a sequence set such as `1:3,7,9:10`.
    private static func uids(inSet set: Substring) -> [UInt32] {
        set.split(separator: ",").flatMap { part -> [UInt32] in
            let bounds = part.split(separator: ":").compactMap { UInt32($0) }
            guard let first = bounds.first else { return [] }
            return Array(first...(bounds.last ?? first))
        }
    }

    static let plain = #"("TEXT" "PLAIN" ("CHARSET" "utf-8") NIL NIL "BASE64" 24 1 NIL NIL NIL NIL)"#
    static let latinQP = #"("TEXT" "PLAIN" ("CHARSET" "ISO-8859-1") NIL NIL "QUOTED-PRINTABLE" 5000 40 NIL NIL NIL NIL)"#
    static let html = #"("TEXT" "HTML" ("CHARSET" "utf-8") NIL NIL "7BIT" 120 2 NIL NIL NIL NIL)"#
    static let pdf = #"("APPLICATION" "PDF" ("NAME" "a.pdf") NIL NIL "BASE64" 9000 NIL ("ATTACHMENT" ("FILENAME" "a.pdf")) NIL NIL)"#
    static let textFile = #"("TEXT" "PLAIN" ("CHARSET" "utf-8" "NAME" "notes.txt") NIL NIL "7BIT" 10 1 NIL ("ATTACHMENT" ("FILENAME" "notes.txt")) NIL NIL)"#
    static let image = #"("IMAGE" "PNG" NIL NIL NIL "BASE64" 9000 NIL NIL NIL NIL)"#

    static func multipart(_ subtype: String, _ parts: String...) -> String {
        "(" + parts.joined() + " \"\(subtype)\" (\"BOUNDARY\" \"b\") NIL NIL NIL)"
    }

    /// BODYSTRUCTURE per UID, and the bodies of their parts per "<uid>|<section>".
    static let structures: [UInt32: String] = [
        // Single text/plain, base64: part 1.
        1: plain,
        // multipart/alternative: the plain part, 1.
        2: multipart("ALTERNATIVE", latinQP, html),
        // multipart/mixed: a PDF, then alternative(plain, html): 2.1.
        3: multipart("MIXED", pdf, multipart("ALTERNATIVE", plain, html)),
        // Only HTML: part 1, fetched with the larger HTML length.
        4: html,
        // mixed with an attached text file and an HTML body: the HTML, 2.
        5: multipart("MIXED", textFile, html),
        // No text at all.
        6: image,
        // UID 7 does not exist.
        // HTML whose first 8 KB are all head: fetched again with the larger length.
        8: bigHTML,
    ]

    static let bigHTML = #"("TEXT" "HTML" ("CHARSET" "utf-8") NIL NIL "7BIT" 20000 2 NIL NIL NIL NIL)"#
    static let longHead = "<html><head><style>" + String(repeating: ".a { color: red; }\r\n", count: 500)
        + "</style></head><body><p>Finally text</p></body></html>"

    static let bodies: [String: String] = [
        "1|1": Data("Hello from UID one".utf8).base64EncodedString(),
        // Truncated quoted-printable, cut mid-escape.
        "2|1": "Gr=FC=DFe aus K=F6ln, bis bald =E",
        "3|2.1": Data("Invoice attached".utf8).base64EncodedString(),
        "4|1": "<html><head><style>p{}</style></head><body><p>Only&nbsp;HTML</p></body></html>",
        "5|2": "<p>The body</p>",
        "8|1": longHead,
    ]

    @Test func picksPartsGroupsBySectionAndDecodes() async throws {
        let behavior = FakeIMAPServer.Behavior(capabilities: Self.caps) { command in
            guard command.hasPrefix("UID FETCH"), let set = command.split(separator: " ").dropFirst(2).first else {
                return nil
            }
            let uids = Self.uids(inSet: set).filter { Self.structures[$0] != nil }
            if command.hasSuffix("(UID BODYSTRUCTURE)") {
                return uids.enumerated().map { "* \($0.offset + 1) FETCH (UID \($0.element) BODYSTRUCTURE \(Self.structures[$0.element]!))" }
                    + ["OK done"]
            }
            guard let match = command.firstMatch(of: /BODY\.PEEK\[([0-9.]+)\]<0\.(\d+)>/) else { return nil }
            let section = String(match.1)
            let length = Int(match.2)!
            return uids.enumerated().compactMap { index, uid -> String? in
                guard let body = Self.bodies["\(uid)|\(section)"] else { return nil }
                let bytes = String(body.utf8.prefix(length))!
                return "* \(index + 1) FETCH (UID \(uid) BODY[\(section)]<0> {\(bytes.utf8.count)}\r\n\(bytes))"
            } + ["OK done"]
        }
        let server = try await FakeIMAPServer.start(behavior)
        let connection = try await server.connect(allowsWrites: false)
        let previews = try await connection.fetchPreviews(in: "INBOX", uidValidity: 7, uids: [8, 7, 6, 5, 4, 3, 2, 1, 1])
        let commands = server.sessionCommands
        // The wrong UIDVALIDITY yields nothing: the UIDs would name other messages.
        let stale = try await connection.fetchPreviews(in: "INBOX", uidValidity: 8, uids: [1])
        await connection.logout()
        await server.stop()

        #expect(previews == [
            1: "Hello from UID one",
            2: "Grüße aus Köln, bis bald",
            3: "Invoice attached",
            4: "Only HTML",
            5: "The body",
            6: "",
            8: "Finally text",
        ])
        // One structure fetch, then one partial fetch per (section, length), all with PEEK,
        // then the HTML that came out empty once more with the larger length.
        #expect(commands == [
            "EXAMINE \"INBOX\"",
            "UID FETCH 1:8 (UID BODYSTRUCTURE)",
            "UID FETCH 1:2 (UID BODY.PEEK[1]<0.2048>)",
            "UID FETCH 4,8 (UID BODY.PEEK[1]<0.8192>)",
            "UID FETCH 5 (UID BODY.PEEK[2]<0.8192>)",
            "UID FETCH 3 (UID BODY.PEEK[2.1]<0.2048>)",
            "UID FETCH 8 (UID BODY.PEEK[1]<0.65536>)",
        ])
        #expect(stale.isEmpty)
    }
}
