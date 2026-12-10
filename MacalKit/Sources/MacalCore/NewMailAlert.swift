import Foundation

/// One notification for new mail: a single message, or a count when many arrive at once
/// (e.g. after the Mac was asleep), so a burst does not fill Notification Center.
public struct NewMailAlert: Sendable, Hashable {
    public var title: String
    public var subtitle: String
    public var body: String
    /// The message it opens; nil for a count, which opens the inbox.
    public var messageID: String?
    /// Groups an account's notifications.
    public var accountID: UUID

    /// More messages than this in one inbox sync become one "N new messages" alert.
    public static let individualLimit = 3

    /// The alerts for one batch of new mail of one account (`NewMailSource.newMail()`).
    public static func alerts(for messages: [MessageSummary], accountName: String) -> [NewMailAlert] {
        guard let accountID = messages.first?.accountID else { return [] }
        if messages.count > individualLimit {
            return [NewMailAlert(
                title: accountName, subtitle: "", body: "\(messages.count) new messages",
                messageID: nil, accountID: accountID
            )]
        }
        return messages.map { message in
            let sender = message.from.first
            let name = sender?.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let subject = message.subject.trimmingCharacters(in: .whitespacesAndNewlines)
            return NewMailAlert(
                title: name.isEmpty ? (sender?.address ?? accountName) : name,
                subtitle: subject.isEmpty ? "No Subject" : subject,
                body: message.preview?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
                messageID: message.id, accountID: accountID
            )
        }
    }
}
