import Foundation
import MacalCore
import MacalMIME
import Testing

@Suite struct AddressListParserTests {
    @Test func simpleAndNamedMailboxes() {
        let addresses = AddressListParser.parse("Anna Example <anna@example.org>, ben@example.org")
        #expect(addresses == [
            EmailAddress(name: "Anna Example", address: "anna@example.org"),
            EmailAddress(name: nil, address: "ben@example.org"),
        ])
    }

    @Test func quotedNamesWithCommasAndEscapes() {
        let addresses = AddressListParser.parse(#""Müller, Hans" <hans@example.de>, "Say \"Hi\"" <hi@example.com>"#)
        #expect(addresses == [
            EmailAddress(name: "Müller, Hans", address: "hans@example.de"),
            EmailAddress(name: #"Say "Hi""#, address: "hi@example.com"),
        ])
    }

    @Test func encodedWordNames() {
        let addresses = AddressListParser.parse(
            "=?iso-8859-1?Q?M=FCller=2C_Hans?= <hans@example.de>, \"=?UTF-8?B?SsO8cmdlbg==?=\" <j@example.de>"
        )
        #expect(addresses == [
            EmailAddress(name: "Müller, Hans", address: "hans@example.de"),
            EmailAddress(name: "Jürgen", address: "j@example.de"),
        ])
    }

    @Test func groupsAreFlattened() {
        let addresses = AddressListParser.parse("Team: a@example.org, \"B\" <b@example.org>;, c@example.org")
        #expect(addresses.map(\.address) == ["a@example.org", "b@example.org", "c@example.org"])
        #expect(AddressListParser.parse("undisclosed-recipients:;").isEmpty)
    }

    @Test func commentsAndObsoleteForms() {
        #expect(AddressListParser.parse("john@example.com (John Doe)") == [EmailAddress(name: "John Doe", address: "john@example.com")])
        #expect(AddressListParser.parse("John Q. Public <john (home)@example.com>") == [
            EmailAddress(name: "John Q. Public", address: "john@example.com"),
        ])
        #expect(AddressListParser.parse("<@relay.example:route@example.com>") == [EmailAddress(name: nil, address: "route@example.com")])
        #expect(AddressListParser.parse("Pete(A nice \\) chap) <pete(his account)@silly.test(his host)>") == [
            EmailAddress(name: "Pete", address: "pete@silly.test"),
        ])
        #expect(AddressListParser.parse("").isEmpty)
        #expect(AddressListParser.parse("John Smith").isEmpty)
    }
}

@Suite struct MailDateParserTests {
    @Test func rfc5322() {
        #expect(MailDateParser.parse("Tue, 5 Mar 2024 14:03:11 +0100") == utc(2024, 3, 5, 13, 3, 11))
        #expect(MailDateParser.parse("Fri, 21 Nov 1997 09:55:06 -0600") == utc(1997, 11, 21, 15, 55, 6))
        #expect(MailDateParser.parse("Thu, 13 Feb 1969 23:32:54 -0330") == utc(1969, 2, 14, 3, 2, 54))
    }

    @Test func obsoleteForms() {
        #expect(MailDateParser.parse("5 Mar 24 14:03 EST") == utc(2024, 3, 5, 19, 3, 0))
        #expect(MailDateParser.parse("Fri, 21 Nov 97 09:55:06 GMT") == utc(1997, 11, 21, 9, 55, 6))
        #expect(MailDateParser.parse("21 Nov 097 09:55:06 PDT") == utc(1997, 11, 21, 16, 55, 6))
        #expect(MailDateParser.parse("Thu,\r\n 13\r\n   Feb\r\n 1969\r\n 23:32\r\n -0330 (Newfoundland Time)") == utc(1969, 2, 14, 3, 2, 0))
        #expect(MailDateParser.parse("Mon, 4 Mar 2024 10:00:00 Z") == utc(2024, 3, 4, 10, 0, 0))
        #expect(MailDateParser.parse("Mon, 4 Mar 2024 10:00:00") == utc(2024, 3, 4, 10, 0, 0))
    }

    @Test func formsSeenInTheWild() {
        #expect(MailDateParser.parse("Tue, 05 Mar 2024 14:03:11 +0100 (CET)") == utc(2024, 3, 5, 13, 3, 11))
        #expect(MailDateParser.parse("Tue Mar  5 14:03:11 2024") == utc(2024, 3, 5, 14, 3, 11))
        #expect(MailDateParser.parse("05-Oct-2024 14:03:11 +0200") == utc(2024, 10, 5, 12, 3, 11))
        #expect(MailDateParser.parse("2024-03-05T14:03:11+01:00") == utc(2024, 3, 5, 13, 3, 11))
        #expect(MailDateParser.parse("Tuesday, 5 March 2024 14:03:11 GMT+0100") == utc(2024, 3, 5, 13, 3, 11))
        #expect(MailDateParser.parse("5 Mar 2024 2:03:11 PM CEST") == utc(2024, 3, 5, 12, 3, 11))
    }

    @Test func garbageGivesNil() {
        #expect(MailDateParser.parse("") == nil)
        #expect(MailDateParser.parse("yesterday") == nil)
        #expect(MailDateParser.parse("32 Foo 2024") == nil)
    }
}
