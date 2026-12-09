import Foundation
import MacalCore
import Testing

@Suite struct HeaderDecodingTests {
    @Test func plainTextIsUnchanged() {
        #expect(HeaderDecoding.decodeEncodedWords("Lunch on Friday?") == "Lunch on Friday?")
    }

    @Test func utf8Base64AdjacentWordsAreJoined() {
        let value = "=?UTF-8?B?w5xiZXJzaWNodA==?= =?UTF-8?B?IE3DpHJ6?="
        #expect(HeaderDecoding.decodeEncodedWords(value) == "Übersicht März")
    }

    @Test func isoLatin1QuotedPrintableAcrossFoldedLines() {
        let value = "=?ISO-8859-1?Q?Gr=FC=DFe_aus?=\r\n =?ISO-8859-1?Q?_M=FCnchen?="
        #expect(HeaderDecoding.decodeEncodedWords(value) == "Grüße aus München")
    }

    @Test func multibyteCharacterSplitAcrossWords() {
        #expect(HeaderDecoding.decodeEncodedWords("=?UTF-8?Q?Caf=C3?= =?UTF-8?Q?=A9?=") == "Café")
    }

    @Test func wordsInDifferentCharsetsAreJoinedWithoutWhitespace() {
        let value = "=?iso-8859-1?q?Gr=FC=DFe?= =?utf-8?b?IGF1cyBLw7ZsbiE=?="
        #expect(HeaderDecoding.decodeEncodedWords(value) == "Grüße aus Köln!")
    }

    @Test func whitespaceBetweenWordAndTextIsKept() {
        #expect(HeaderDecoding.decodeEncodedWords("Re: =?utf-8?q?caf=C3=A9?= time") == "Re: café time")
        #expect(HeaderDecoding.decodeEncodedWords("=?utf-8?q?a?= b =?utf-8?q?c?=") == "a b c")
    }

    @Test func lowercaseEncodingAndLanguageSuffix() {
        #expect(HeaderDecoding.decodeEncodedWords("=?utf-8*de?q?Stra=C3=9Fe?=") == "Straße")
    }

    @Test func otherCharsets() {
        #expect(HeaderDecoding.decodeEncodedWords("=?windows-1252?Q?=93Hi=94_=80?=") == "\u{201C}Hi\u{201D} €")
        #expect(HeaderDecoding.decodeEncodedWords("=?KOI8-R?B?8NLJ18XU?=") == "Привет")
        #expect(HeaderDecoding.decodeEncodedWords("=?ISO-2022-JP?B?GyRCJDMkcyRLJEEkTxsoQg==?=") == "こんにちは")
    }

    @Test func malformedWordsAreLeftUntouched() {
        #expect(HeaderDecoding.decodeEncodedWords("=?utf-8?x?abc?=") == "=?utf-8?x?abc?=")
        #expect(HeaderDecoding.decodeEncodedWords("=?utf-8?B?***?=") == "=?utf-8?B?***?=")
        #expect(HeaderDecoding.decodeEncodedWords("=?utf-8?Q?no end") == "=?utf-8?Q?no end")
        #expect(HeaderDecoding.decodeEncodedWords("price =? 5") == "price =? 5")
    }

    @Test func unfoldsHeaderLines() {
        #expect(HeaderDecoding.decodeEncodedWords("A long\r\n\tsubject\r\n line") == "A long\tsubject line")
    }

    @Test func headerBytesFallBackToWindows1252() {
        #expect(HeaderDecoding.decodeHeaderBytes(Data("Grüße".utf8)) == "Grüße")
        #expect(HeaderDecoding.decodeHeaderBytes(Data([0x47, 0x72, 0xFC, 0xDF, 0x65, 0x20, 0x80])) == "Grüße €")
    }
}
