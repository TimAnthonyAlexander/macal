import AppKit
import EventKit
import Foundation
import Observation
import SwiftUI

/// Wraps EKEventStore for the calendar UI: authorization, calendars grouped by account,
/// per-calendar visibility, range queries and event writes.
@MainActor
@Observable
final class CalendarStore {
    enum Access {
        case notDetermined, denied, writeOnly, granted
    }

    struct StoreError: Identifiable {
        let id = UUID()
        let title: String
        let message: String
    }

    private(set) var access: Access
    private(set) var sourceGroups: [CalendarSourceGroup] = []
    /// Increments whenever the underlying data changes; views reload their range on change.
    private(set) var revision = 0
    var error: StoreError?

    private(set) var hiddenCalendarIDs: Set<String>

    @ObservationIgnored private let eventStore: EKEventStore?
    @ObservationIgnored private var changeObserver: NSObjectProtocol?
    @ObservationIgnored private var inMemoryEvents: [CalendarEvent] = []

    private static let hiddenKey = "calendar.hiddenCalendarIDs"

    init() {
        let store = EKEventStore()
        eventStore = store
        access = Self.mapAccess(EKEventStore.authorizationStatus(for: .event))
        hiddenCalendarIDs = Set(UserDefaults.standard.stringArray(forKey: Self.hiddenKey) ?? [])
        changeObserver = NotificationCenter.default.addObserver(
            forName: .EKEventStoreChanged, object: store, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.reloadSources()
                self?.revision += 1
            }
        }
        if access == .granted { reloadSources() }
    }

    /// In-memory store with no EventKit backing. Used by SwiftUI previews only.
    init(inMemoryGroups: [CalendarSourceGroup], events: [CalendarEvent]) {
        eventStore = nil
        access = .granted
        hiddenCalendarIDs = []
        sourceGroups = inMemoryGroups
        inMemoryEvents = events
    }

    // MARK: Authorization

    func requestAccess() async {
        guard let eventStore else { return }
        do {
            _ = try await eventStore.requestFullAccessToEvents()
        } catch {
            self.error = StoreError(title: "Calendar Access Failed", message: error.localizedDescription)
        }
        access = Self.mapAccess(EKEventStore.authorizationStatus(for: .event))
        if access == .granted {
            eventStore.reset()
            reloadSources()
            revision += 1
        }
    }

    func openPrivacySettings() {
        let link = "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Calendars"
        if let url = URL(string: link) {
            NSWorkspace.shared.open(url)
        }
    }

    private static func mapAccess(_ status: EKAuthorizationStatus) -> Access {
        switch status {
        case .fullAccess: .granted
        case .writeOnly: .writeOnly
        case .notDetermined: .notDetermined
        case .denied, .restricted: .denied
        @unknown default: .denied
        }
    }

    // MARK: Calendars

    var allCalendars: [CalendarInfo] { sourceGroups.flatMap(\.calendars) }

    var writableCalendars: [CalendarInfo] { allCalendars.filter(\.allowsModifications) }

    func calendar(withID id: String) -> CalendarInfo? {
        allCalendars.first { $0.id == id }
    }

    /// The calendar new events go to: the system default when writable, else the first writable one.
    var defaultCalendarID: String? {
        if let id = eventStore?.defaultCalendarForNewEvents?.calendarIdentifier,
           writableCalendars.contains(where: { $0.id == id }) {
            return id
        }
        return writableCalendars.first(where: { isVisible($0.id) })?.id ?? writableCalendars.first?.id
    }

    func isVisible(_ calendarID: String) -> Bool {
        !hiddenCalendarIDs.contains(calendarID)
    }

    func setVisible(_ visible: Bool, calendarID: String) {
        if visible {
            hiddenCalendarIDs.remove(calendarID)
        } else {
            hiddenCalendarIDs.insert(calendarID)
        }
        UserDefaults.standard.set(Array(hiddenCalendarIDs).sorted(), forKey: Self.hiddenKey)
        revision += 1
    }

    private func reloadSources() {
        guard let eventStore else { return }
        sourceGroups = eventStore.sources
            .compactMap { source -> CalendarSourceGroup? in
                let calendars = source.calendars(for: .event)
                    .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
                    .map { calendar in
                        CalendarInfo(
                            id: calendar.calendarIdentifier,
                            title: calendar.title,
                            color: Color(cgColor: calendar.cgColor),
                            allowsModifications: calendar.allowsContentModifications
                        )
                    }
                guard !calendars.isEmpty else { return nil }
                return CalendarSourceGroup(
                    id: source.sourceIdentifier,
                    title: source.title,
                    typeName: Self.typeName(of: source),
                    calendars: calendars
                )
            }
            .sorted { lhs, rhs in
                let lhsRank = Self.sortRank(lhs.typeName), rhsRank = Self.sortRank(rhs.typeName)
                if lhsRank != rhsRank { return lhsRank < rhsRank }
                return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
            }
    }

    private static func typeName(of source: EKSource) -> String {
        switch source.sourceType {
        case .local: "On My Mac"
        case .exchange: "Exchange"
        case .calDAV: "CalDAV"
        case .mobileMe: "iCloud"
        case .subscribed: "Subscribed"
        case .birthdays: "Other"
        @unknown default: "Other"
        }
    }

    /// Accounts first, subscriptions and generated calendars last.
    private static func sortRank(_ typeName: String) -> Int {
        switch typeName {
        case "Subscribed": 1
        case "Other": 2
        default: 0
        }
    }

    // MARK: Queries

    /// Event occurrences overlapping `interval` in visible calendars, sorted by start.
    func events(in interval: DateInterval) -> [CalendarEvent] {
        guard access == .granted else { return [] }
        guard let eventStore else {
            return inMemoryEvents
                .filter { isVisible($0.calendarID) && $0.start < interval.end && $0.end > interval.start }
                .sorted { $0.start < $1.start }
        }
        let calendars = eventStore.calendars(for: .event).filter { isVisible($0.calendarIdentifier) }
        guard !calendars.isEmpty else { return [] }
        let predicate = eventStore.predicateForEvents(
            withStart: interval.start, end: interval.end, calendars: calendars
        )
        return eventStore.events(matching: predicate)
            .map(Self.snapshot)
            .sorted { $0.start < $1.start }
    }

    private static func snapshot(_ event: EKEvent) -> CalendarEvent {
        let calendar = event.calendar
        let identifier = event.eventIdentifier ?? event.calendarItemIdentifier
        return CalendarEvent(
            id: "\(identifier)|\(event.startDate.timeIntervalSinceReferenceDate)",
            eventIdentifier: event.eventIdentifier,
            title: event.title ?? "",
            start: event.startDate,
            end: event.endDate,
            isAllDay: event.isAllDay,
            calendarID: calendar?.calendarIdentifier ?? "",
            calendarTitle: calendar?.title ?? "",
            color: calendar.map { Color(cgColor: $0.cgColor) } ?? .gray,
            location: event.location?.nilIfBlank,
            notes: event.notes?.nilIfBlank,
            url: event.url,
            isRecurring: event.hasRecurrenceRules || event.isDetached,
            isEditable: calendar?.allowsContentModifications ?? false
        )
    }

    // MARK: Writes

    /// Creates or updates the event described by `draft`. Returns false and sets `error` on failure.
    @discardableResult
    func save(_ draft: EventDraft, span: RecurrenceSpan = .thisEvent) -> Bool {
        let failureTitle = draft.isNew ? "Couldn't Create Event" : "Couldn't Save Event"
        guard let calendarID = draft.calendarID else {
            error = StoreError(title: failureTitle, message: "Choose a calendar for this event.")
            return false
        }
        let (start, end) = normalizedDates(for: draft)

        guard let eventStore else {
            saveInMemory(draft, calendarID: calendarID, start: start, end: end)
            return true
        }

        let event: EKEvent
        if let original = draft.original {
            guard let existing = ekEvent(for: original) else {
                error = StoreError(title: failureTitle, message: "The event no longer exists.")
                return false
            }
            event = existing
        } else {
            event = EKEvent(eventStore: eventStore)
        }

        guard let calendar = eventStore.calendar(withIdentifier: calendarID),
              calendar.allowsContentModifications else {
            error = StoreError(title: failureTitle, message: "The selected calendar is read-only.")
            return false
        }

        event.calendar = calendar
        event.title = draft.title.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank ?? "New Event"
        event.isAllDay = draft.isAllDay
        event.startDate = start
        event.endDate = end
        event.location = draft.location.nilIfBlank
        event.notes = draft.notes.nilIfBlank

        do {
            try eventStore.save(event, span: span.ekSpan, commit: true)
            revision += 1
            return true
        } catch {
            eventStore.reset()
            self.error = StoreError(title: failureTitle, message: error.localizedDescription)
            revision += 1
            return false
        }
    }

    /// Moves an occurrence to a new time range, keeping everything else.
    @discardableResult
    func move(_ event: CalendarEvent, start: Date, end: Date, span: RecurrenceSpan = .thisEvent) -> Bool {
        var draft = EventDraft(event: event)
        draft.start = start
        draft.end = end
        return save(draft, span: span)
    }

    @discardableResult
    func delete(_ event: CalendarEvent, span: RecurrenceSpan = .thisEvent) -> Bool {
        guard let eventStore else {
            inMemoryEvents.removeAll { $0.id == event.id }
            revision += 1
            return true
        }
        guard let existing = ekEvent(for: event) else {
            error = StoreError(title: "Couldn't Delete Event", message: "The event no longer exists.")
            return false
        }
        do {
            try eventStore.remove(existing, span: span.ekSpan, commit: true)
            revision += 1
            return true
        } catch {
            eventStore.reset()
            self.error = StoreError(title: "Couldn't Delete Event", message: error.localizedDescription)
            revision += 1
            return false
        }
    }

    /// Resolves the exact occurrence. `event(withIdentifier:)` returns the first occurrence of a
    /// recurring series, so recurring events are looked up by their occurrence start instead.
    private func ekEvent(for event: CalendarEvent) -> EKEvent? {
        guard let eventStore, let identifier = event.eventIdentifier,
              let base = eventStore.event(withIdentifier: identifier) else { return nil }
        guard event.isRecurring else { return base }
        let predicate = eventStore.predicateForEvents(
            withStart: event.start.addingTimeInterval(-1),
            end: event.end.addingTimeInterval(1),
            calendars: base.calendar.map { [$0] }
        )
        return eventStore.events(matching: predicate).first {
            $0.eventIdentifier == identifier && $0.startDate == event.start
        }
    }

    private func normalizedDates(for draft: EventDraft) -> (Date, Date) {
        let calendar = Calendar.autoupdatingCurrent
        if draft.isAllDay {
            let start = calendar.startOfDay(for: draft.start)
            let end = max(start, calendar.startOfDay(for: draft.end))
            return (start, end)
        }
        return (draft.start, max(draft.end, draft.start))
    }

    private func saveInMemory(_ draft: EventDraft, calendarID: String, start: Date, end: Date) {
        let info = calendar(withID: calendarID)
        var storedEnd = end
        if draft.isAllDay {
            // Match EventKit, which reports all-day ends as the last second of the last day.
            let calendar = Calendar.autoupdatingCurrent
            storedEnd = calendar.date(byAdding: .day, value: 1, to: end)?.addingTimeInterval(-1) ?? end
        }
        let event = CalendarEvent(
            id: draft.original?.id ?? UUID().uuidString,
            eventIdentifier: draft.original?.eventIdentifier,
            title: draft.title,
            start: start,
            end: storedEnd,
            isAllDay: draft.isAllDay,
            calendarID: calendarID,
            calendarTitle: info?.title ?? "",
            color: info?.color ?? .gray,
            location: draft.location.nilIfBlank,
            notes: draft.notes.nilIfBlank,
            url: draft.original?.url,
            isRecurring: draft.original?.isRecurring ?? false,
            isEditable: true
        )
        inMemoryEvents.removeAll { $0.id == event.id }
        inMemoryEvents.append(event)
        revision += 1
    }
}

private extension RecurrenceSpan {
    var ekSpan: EKSpan {
        switch self {
        case .thisEvent: .thisEvent
        case .futureEvents: .futureEvents
        }
    }
}

fileprivate extension String {
    var nilIfBlank: String? {
        trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : self
    }
}
