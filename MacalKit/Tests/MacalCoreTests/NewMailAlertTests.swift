import Foundation
import MacalCore
import Testing

struct NewMailAlertTests {
    let account = UUID()

    func message(_ uid: UInt32, from: EmailAddress?, subject: String = "Hello", preview: String? = nil) -> MessageSummary {
        var summary = MessageSummary(
            accountID: account, folderPath: "INBOX", uidValidity: 1, uid: uid, messageID: "\(uid)@test",
            subject: subject, from: from.map { [$0] } ?? [], to: [], cc: [], date: Date(timeIntervalSince1970: Double(uid)),
            flags: [], size: 100, hasAttachments: false
        )
        summary.preview = preview
        return summary
    }

    @Test func fewMessagesGetOneAlertEach() {
        let alerts = NewMailAlert.alerts(for: [
            message(1, from: EmailAddress(name: "Anna Berg", address: "anna@example.com"), preview: " Hi there "),
            message(2, from: EmailAddress(name: nil, address: "bob@example.com"), subject: "  "),
        ], accountName: "Work")
        #expect(alerts.map(\.title) == ["Anna Berg", "bob@example.com"])
        #expect(alerts.map(\.subtitle) == ["Hello", "No Subject"])
        #expect(alerts.map(\.body) == ["Hi there", ""])
        #expect(alerts.compactMap(\.messageID).count == 2)
    }

    @Test func manyMessagesBecomeOneCount() {
        let alerts = NewMailAlert.alerts(
            for: (1...4).map { message($0, from: nil) }, accountName: "Work")
        #expect(alerts.count == 1)
        #expect(alerts.first?.title == "Work")
        #expect(alerts.first?.body == "4 new messages")
        #expect(alerts.first?.messageID == nil)
    }

    @Test func noMessagesNoAlerts() {
        #expect(NewMailAlert.alerts(for: [], accountName: "Work").isEmpty)
    }
}
