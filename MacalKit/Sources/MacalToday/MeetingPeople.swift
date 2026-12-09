import Foundation
import MacalCore

/// An organizer or attendee of an event, as EventKit describes it.
public struct MeetingParticipant: Sendable, Hashable {
    /// `EKParticipant.url`: usually `mailto:`, sometimes a server principal URL.
    public var url: URL
    /// `EKParticipant.isCurrentUser`.
    public var isCurrentUser: Bool

    public init(url: URL, isCurrentUser: Bool = false) {
        self.url = url
        self.isCurrentUser = isCurrentUser
    }
}

/// The people of today's events, matched against mail senders.
public enum MeetingPeople {
    /// The lowercased address of a `mailto:` URL ("mailto:Anna%40Example.com?subject=x" is
    /// "anna@example.com"). Nil for any other scheme or an empty address.
    public static func address(of url: URL) -> String? {
        let text = url.absoluteString
        guard let colon = text.firstIndex(of: ":"),
              text[..<colon].lowercased() == "mailto" else { return nil }
        var rest = text[text.index(after: colon)...]
        if let query = rest.firstIndex(of: "?") { rest = rest[..<query] }
        let decoded = String(rest).removingPercentEncoding ?? String(rest)
        let address = decoded.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return address.isEmpty || !address.contains("@") ? nil : address
    }

    /// The addresses of `participants`, without the user: neither `isCurrentUser` nor any of
    /// `ownAddresses` (compared case-insensitively).
    public static func addresses(of participants: [MeetingParticipant], excluding ownAddresses: Set<String>) -> Set<String> {
        let own = Set(ownAddresses.map(normalized))
        var result = Set<String>()
        for participant in participants where !participant.isCurrentUser {
            guard let address = address(of: participant.url), !own.contains(address) else { continue }
            result.insert(address)
        }
        return result
    }

    /// Lowercased and trimmed, as addresses are compared everywhere here.
    public static func normalized(_ address: String) -> String {
        address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// One group per event that has messages, in event order. Each message goes under the first
    /// event (in the given order) one of its From addresses attends; the messages keep their order.
    public static func group(
        _ messages: [MessageSummary], by events: [(id: String, addresses: Set<String>)]
    ) -> [(eventID: String, messages: [MessageSummary])] {
        var byEvent: [String: [MessageSummary]] = [:]
        for message in messages {
            let senders = Set(message.from.map { normalized($0.address) })
            guard let event = events.first(where: { !$0.addresses.isDisjoint(with: senders) }) else { continue }
            byEvent[event.id, default: []].append(message)
        }
        var seen = Set<String>()
        return events.compactMap { event in
            guard seen.insert(event.id).inserted, let messages = byEvent[event.id] else { return nil }
            return (event.id, messages)
        }
    }
}

/// Invitations the user has not answered, for the Today view. The invitations feature
/// provides the real source; until then the view uses `NoUnansweredInvitations`.
public protocol UnansweredInvitationsSource: Sendable {
    /// Cached invitation messages without a reply, newest first. Emits the current list first,
    /// then every change.
    func unansweredInvitations() -> AsyncStream<[MessageSummary]>
}

/// Always empty: the section stays hidden.
public struct NoUnansweredInvitations: UnansweredInvitationsSource {
    public init() {}

    public func unansweredInvitations() -> AsyncStream<[MessageSummary]> {
        AsyncStream { continuation in
            continuation.yield([])
            continuation.finish()
        }
    }
}
