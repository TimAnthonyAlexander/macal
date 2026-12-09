import Foundation
import MacalMIME
import Synchronization

/// A calendar event Macal created for an invitation (EventKit's `calendarItemIdentifier`).
/// Only these are ever removed on Decline; events the server added stay untouched.
public struct InvitationCalendarCopy: Codable, Sendable, Hashable {
    public var calendarItemIdentifier: String
    public var calendarID: String

    public init(calendarItemIdentifier: String, calendarID: String) {
        self.calendarItemIdentifier = calendarItemIdentifier
        self.calendarID = calendarID
    }
}

/// What Macal remembers about one invited event (UID + RECURRENCE-ID).
public struct InvitationRecord: Codable, Sendable, Hashable {
    /// The user's answer; nil while unanswered.
    public var answer: InvitationReply.Answer?
    /// The SEQUENCE the answer was given to. A later update shows the buttons again.
    public var answeredSequence: Int?
    public var answeredAt: Date?
    /// The calendar the user picked for this event.
    public var calendarID: String?
    public var calendarCopy: InvitationCalendarCopy?
    /// Every version seen, ascending by sequence, for "Updated" diffs.
    public var versions: [InvitationSnapshot]
    /// For pruning: the last time anything here changed.
    public var touched: Date

    public init(
        answer: InvitationReply.Answer? = nil, answeredSequence: Int? = nil, answeredAt: Date? = nil,
        calendarID: String? = nil, calendarCopy: InvitationCalendarCopy? = nil,
        versions: [InvitationSnapshot] = [], touched: Date = Date()
    ) {
        self.answer = answer
        self.answeredSequence = answeredSequence
        self.answeredAt = answeredAt
        self.calendarID = calendarID
        self.calendarCopy = calendarCopy
        self.versions = versions
        self.touched = touched
    }

    /// The newest version seen with a lower sequence than `sequence`.
    public func version(before sequence: Int) -> InvitationSnapshot? {
        versions.last { $0.sequence < sequence }
    }
}

/// The user's answers, the versions seen of each invited event and the calendar copies Macal
/// created, as one JSON value in `UserDefaults`. Keyed by `InvitationKey.eventKey`.
public final class InvitationStore: Sendable {
    // UserDefaults is thread-safe; every read-modify-write goes through `records`' lock.
    private nonisolated(unsafe) let defaults: UserDefaults
    private let key: String
    private let records: Mutex<[String: InvitationRecord]>
    private let observers = Mutex<[UUID: AsyncStream<Void>.Continuation]>([:])

    /// Records kept; the least recently touched go first.
    static let capacity = 1_000

    public init(defaults: UserDefaults = .standard, key: String = "invitations.records") {
        self.defaults = defaults
        self.key = key
        let stored = defaults.data(forKey: key)
            .flatMap { try? JSONDecoder().decode([String: InvitationRecord].self, from: $0) } ?? [:]
        records = Mutex(stored)
    }

    public func record(for key: InvitationKey) -> InvitationRecord? {
        records.withLock { $0[key.eventKey] }
    }

    /// Every record, by `InvitationKey.eventKey`.
    public func allRecords() -> [String: InvitationRecord] {
        records.withLock { $0 }
    }

    /// Remembers this version if its sequence is new. Returns the record afterwards. Does not
    /// notify observers: versions do not change what is answered.
    @discardableResult
    public func noteVersion(_ snapshot: InvitationSnapshot, for key: InvitationKey, now: Date = Date()) -> InvitationRecord {
        update(key, notify: false) { record in
            guard !record.versions.contains(where: { $0.sequence == snapshot.sequence }) else { return }
            record.versions.append(snapshot)
            record.versions.sort { $0.sequence < $1.sequence }
            // Older versions than the last few are never compared against.
            if record.versions.count > 5 { record.versions.removeFirst(record.versions.count - 5) }
            record.touched = now
        }
    }

    /// Sets (or with nil clears) the answer. Returns the record as it was before, for undoing.
    @discardableResult
    public func setAnswer(_ answer: InvitationReply.Answer?, sequence: Int, for key: InvitationKey, now: Date = Date()) -> InvitationRecord? {
        let previous = record(for: key)
        update(key, notify: true) { record in
            record.answer = answer
            record.answeredSequence = answer == nil ? nil : sequence
            record.answeredAt = answer == nil ? nil : now
            record.touched = now
        }
        return previous
    }

    /// Puts back the answer of a record returned by `setAnswer`, keeping versions and calendar.
    public func restoreAnswer(_ previous: InvitationRecord?, for key: InvitationKey) {
        update(key, notify: true) { record in
            record.answer = previous?.answer
            record.answeredSequence = previous?.answeredSequence
            record.answeredAt = previous?.answeredAt
        }
    }

    public func setCalendar(_ calendarID: String?, copy: InvitationCalendarCopy?, for key: InvitationKey, now: Date = Date()) {
        update(key, notify: false) { record in
            record.calendarID = calendarID ?? record.calendarID
            record.calendarCopy = copy
            record.touched = now
        }
    }

    /// Emits whenever an answer changes (not right away).
    public func answerChanges() -> AsyncStream<Void> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            observers.withLock { $0[id] = continuation }
            continuation.onTermination = { [weak self] _ in
                self?.observers.withLock { $0[id] = nil }
            }
        }
    }

    @discardableResult
    private func update(_ key: InvitationKey, notify shouldNotify: Bool, _ change: (inout InvitationRecord) -> Void) -> InvitationRecord {
        let result = records.withLock { records -> InvitationRecord in
            var record = records[key.eventKey] ?? InvitationRecord()
            let before = record
            change(&record)
            guard record != before else { return record }
            records[key.eventKey] = record
            if records.count > Self.capacity {
                let oldest = records.sorted { $0.value.touched < $1.value.touched }.prefix(records.count - Self.capacity)
                for (eventKey, _) in oldest where eventKey != key.eventKey { records[eventKey] = nil }
            }
            save(records)
            return record
        }
        if shouldNotify { notify() }
        return result
    }

    private func save(_ records: [String: InvitationRecord]) {
        if let data = try? JSONEncoder().encode(records) { defaults.set(data, forKey: key) }
    }

    private func notify() {
        for continuation in observers.withLock({ Array($0.values) }) { continuation.yield() }
    }
}
