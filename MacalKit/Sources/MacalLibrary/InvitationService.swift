import Dispatch
import Foundation
import GRDB
import MacalCore
import MacalMIME
import MacalToday
import Synchronization

/// What the invitation card shows besides the invitation itself.
public struct InvitationStatus: Sendable, Hashable {
    /// The user's answer; nil while unanswered.
    public var answer: InvitationReply.Answer?
    /// True when `answer` comes from the invitation's own PARTSTAT for the user (answered
    /// in another client), not from an answer given in Macal.
    public var answeredElsewhere: Bool
    /// The invitation is a newer version than the one the user answered.
    public var isNewerThanAnswer: Bool
    /// A REQUEST that changes an event sent before: SEQUENCE above 0 or an older version seen.
    public var isUpdate: Bool
    /// What changed since the newest older version seen. Empty when none was seen.
    public var changes: [InvitationChange]
    /// The calendar the user picked for this event before.
    public var calendarID: String?
    /// The calendar event Macal created for it, if any.
    public var calendarCopy: InvitationCalendarCopy?
    /// One of the user's accounts organizes the event, so there is nothing to answer.
    public var isOrganizer: Bool

    public init(
        answer: InvitationReply.Answer? = nil, answeredElsewhere: Bool = false, isNewerThanAnswer: Bool = false,
        isUpdate: Bool = false, changes: [InvitationChange] = [], calendarID: String? = nil,
        calendarCopy: InvitationCalendarCopy? = nil, isOrganizer: Bool = false
    ) {
        self.answer = answer
        self.answeredElsewhere = answeredElsewhere
        self.isNewerThanAnswer = isNewerThanAnswer
        self.isUpdate = isUpdate
        self.changes = changes
        self.calendarID = calendarID
        self.calendarCopy = calendarCopy
        self.isOrganizer = isOrganizer
    }
}

/// Invitations in mail: reading them from messages, remembering answers and versions,
/// answering the organizer, and the list of unanswered ones for the Today view.
///
/// The calendar side (creating the event through EventKit) is the app's; it records the
/// copies it creates with `records.setCalendar`.
public final class InvitationService: UnansweredInvitationsSource, Sendable {
    public let records: InvitationStore
    private let store: MailStore
    private let library: GRDBMailLibrary
    private let accounts: any AccountRepository
    private let outbox: any MailOutbox
    private let now: @Sendable () -> Date
    private let localZone: TimeZone
    /// Parsed invitations by `MessageSummary.id`; nil for messages without one. Only messages
    /// whose body was read are here.
    private let parsed = Mutex<[String: Invitation?]>([:])
    private let observationQueue = DispatchQueue(label: "de.timanthonyalexander.Macal.invitation-observation")

    /// How many of the newest cached Inbox messages the unanswered list looks at.
    static let scanLimit = 500
    static let parsedCapacity = 2_000

    public init(
        store: MailStore, library: GRDBMailLibrary, accounts: any AccountRepository, outbox: any MailOutbox,
        records: InvitationStore = InvitationStore(), localZone: TimeZone = .autoupdatingCurrent,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.store = store
        self.library = library
        self.accounts = accounts
        self.outbox = outbox
        self.records = records
        self.localZone = localZone
        self.now = now
    }

    // MARK: - Reading

    /// The REQUEST or CANCEL in the message's text/calendar part (or .ics file), or nil.
    /// Downloads the body (BODY.PEEK) when it is not cached yet.
    public func invitation(in message: MessageSummary) async -> Invitation? {
        if let known = parsed.withLock({ $0[message.id] }) { return known }
        guard let raw = try? await library.rawMessage(for: message) else { return nil }
        return await remember(Self.parse(raw), for: message)
    }

    /// The invitation of a message whose body is cached; never downloads.
    private func cachedInvitation(in message: MessageSummary) async -> Invitation? {
        if let known = parsed.withLock({ $0[message.id] }) { return known }
        guard let raw = try? await store.rawBody(for: message) else { return nil }
        return await remember(Self.parse(raw), for: message)
    }

    @concurrent private static func parse(_ raw: Data) async -> Invitation? {
        Invitation(rawMessage: raw)
    }

    private func remember(_ invitation: Invitation?, for message: MessageSummary) -> Invitation? {
        parsed.withLock { parsed in
            if parsed.count >= Self.parsedCapacity { parsed.removeAll(keepingCapacity: true) }
            parsed[message.id] = .some(invitation)
        }
        if let invitation, invitation.kind == .request {
            records.noteVersion(invitation.snapshot(localZone: localZone), for: invitation.key, now: now())
        }
        return invitation
    }

    /// The user's addresses: every account's address, lowercased.
    public func ownAddresses() -> [String] {
        ((try? accounts.allAccounts()) ?? []).map { $0.emailAddress.trimmingCharacters(in: .whitespaces).lowercased() }
    }

    public func status(of invitation: Invitation) -> InvitationStatus {
        Self.status(of: invitation, record: records.record(for: invitation.key), ownAddresses: ownAddresses(), localZone: localZone)
    }

    static func status(of invitation: Invitation, record: InvitationRecord?, ownAddresses: [String], localZone: TimeZone) -> InvitationStatus {
        var status = InvitationStatus(calendarID: record?.calendarID, calendarCopy: record?.calendarCopy)
        status.isOrganizer = invitation.isOrganized(byAnyOf: ownAddresses)
        if let answer = record?.answer {
            status.answer = answer
            status.isNewerThanAnswer = (record?.answeredSequence ?? 0) < invitation.event.sequence
        } else if let answer = answerInInvitation(invitation, ownAddresses: ownAddresses) {
            status.answer = answer
            status.answeredElsewhere = true
        }
        guard invitation.kind == .request else { return status }
        let previous = record?.version(before: invitation.event.sequence)
        status.isUpdate = previous != nil || invitation.event.sequence > 0
        if let previous {
            status.changes = invitation.snapshot(localZone: localZone).changes(since: previous)
        }
        return status
    }

    /// The user's PARTSTAT in the invitation when it is an answer (servers send updates with
    /// the status the user gave elsewhere).
    static func answerInInvitation(_ invitation: Invitation, ownAddresses: [String]) -> InvitationReply.Answer? {
        switch invitation.attendee(forAnyOf: ownAddresses)?.status {
        case .accepted: .accept
        case .tentative: .maybe
        case .declined: .decline
        default: nil
        }
    }

    // MARK: - Answering

    /// Records the answer right away, then sends the METHOD:REPLY to the organizer from the
    /// account that received `message`. On failure the answer is taken back and the error
    /// thrown. Nothing is sent when the user organizes the event or there is no organizer.
    public func answer(_ answer: InvitationReply.Answer, to invitation: Invitation, in message: MessageSummary) async throws {
        let key = invitation.key
        let previous = records.setAnswer(answer, sequence: invitation.event.sequence, for: key, now: now())
        do {
            let own = ownAddresses()
            guard invitation.event.organizer != nil, !invitation.isOrganized(byAnyOf: own) else { return }
            guard let account = try accounts.allAccounts().first(where: { $0.id == message.accountID }) else {
                throw MailLibraryError.accountNotFound(message.accountID)
            }
            let reply = try InvitationReply.message(
                for: invitation, answer: answer, from: account.fromAddress, ownAddresses: own,
                stamp: now(), inReplyTo: message.messageID
            )
            try await outbox.send(reply, from: account.id)
        } catch {
            records.restoreAnswer(previous, for: key)
            throw error
        }
    }

    // MARK: - Unanswered

    struct Candidate: Sendable, Equatable {
        var message: MessageSummary
        var hasBody: Bool
    }

    /// Cached Inbox messages (the newest `scanLimit` across accounts) whose newest invitation
    /// version is a REQUEST the user has not answered, does not organize, and that has not
    /// ended. One message per event, newest first. Emits the current list first, then every
    /// change (new mail, downloaded bodies, answers).
    public func unansweredInvitations() -> AsyncStream<[MessageSummary]> {
        let reader = store.dbPool
        let queue = observationQueue
        let limit = Self.scanLimit
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let (triggers, trigger) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let latest = LatestCandidates()
            let cancellable = ValueObservation
                .tracking { db in try Self.fetchCandidates(db, limit: limit) }
                .removeDuplicates()
                .start(
                    in: reader,
                    scheduling: .async(onQueue: queue),
                    onError: { _ in continuation.finish() },
                    onChange: { candidates in
                        latest.value.withLock { $0 = candidates }
                        trigger.yield()
                    }
                )
            let answers = Task { [records] in
                for await _ in records.answerChanges() { trigger.yield() }
            }
            let worker = Task { [weak self] in
                var last: [MessageSummary]?
                for await _ in triggers {
                    guard let self, let candidates = latest.value.withLock({ $0 }) else { continue }
                    let result = await self.unanswered(in: candidates)
                    if result != last {
                        last = result
                        continuation.yield(result)
                    }
                }
            }
            continuation.onTermination = { _ in
                cancellable.cancel()
                answers.cancel()
                worker.cancel()
                trigger.finish()
            }
        }
    }

    private final class LatestCandidates: Sendable {
        let value = Mutex<[Candidate]?>(nil)
    }

    private func unanswered(in candidates: [Candidate]) async -> [MessageSummary] {
        var found: [(message: MessageSummary, invitation: Invitation)] = []
        for candidate in candidates where candidate.hasBody {
            if Task.isCancelled { return [] }
            if let invitation = await cachedInvitation(in: candidate.message) {
                found.append((candidate.message, invitation))
            }
        }
        return Self.unanswered(found, records: records.allRecords(), ownAddresses: ownAddresses(), now: now(), localZone: localZone)
    }

    /// The rule behind `unansweredInvitations()`, on plain values. Per event (UID +
    /// RECURRENCE-ID) the newest version decides: highest SEQUENCE, then CANCEL over REQUEST,
    /// then the newer message.
    static func unanswered(
        _ items: [(message: MessageSummary, invitation: Invitation)], records: [String: InvitationRecord],
        ownAddresses: [String], now: Date, localZone: TimeZone
    ) -> [MessageSummary] {
        var newest: [String: (message: MessageSummary, invitation: Invitation)] = [:]
        for item in items {
            let eventKey = item.invitation.key.eventKey
            guard let current = newest[eventKey] else {
                newest[eventKey] = item
                continue
            }
            if supersedes(item, current) { newest[eventKey] = item }
        }
        return newest.values
            .filter { item in
                let invitation = item.invitation
                guard invitation.kind == .request,
                      records[invitation.key.eventKey]?.answer == nil,
                      answerInInvitation(invitation, ownAddresses: ownAddresses) == nil,
                      !invitation.isOrganized(byAnyOf: ownAddresses) else { return false }
                // A series stays relevant after its first occurrence.
                if invitation.event.rrule != nil { return true }
                guard let end = invitation.end(localZone: localZone) else { return true }
                return end > now
            }
            .map(\.message)
            .sorted { ($0.date, $0.uid) > ($1.date, $1.uid) }
    }

    private static func supersedes(
        _ item: (message: MessageSummary, invitation: Invitation),
        _ other: (message: MessageSummary, invitation: Invitation)
    ) -> Bool {
        let sequence = item.invitation.event.sequence, otherSequence = other.invitation.event.sequence
        if sequence != otherSequence { return sequence > otherSequence }
        if item.invitation.kind != other.invitation.kind { return item.invitation.kind == .cancel }
        return item.message.date > other.message.date
    }

    static func fetchCandidates(_ db: Database, limit: Int) throws -> [Candidate] {
        try Row.fetchAll(
            db,
            sql: """
                SELECT message.*, message.bodyFile IS NOT NULL AS hasBody FROM message
                JOIN folder ON folder.accountID = message.accountID AND folder.path = message.folderPath
                WHERE folder.role = ?
                ORDER BY message.date DESC, message.accountID, message.uid DESC LIMIT ?
                """,
            arguments: [FolderRole.inbox.rawValue, max(limit, 0)]
        ).compactMap { row in
            MailStore.summary(from: row).map { Candidate(message: $0, hasBody: row["hasBody"]) }
        }
    }
}
