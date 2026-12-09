import Foundation
import MacalKit
import Observation

/// Undo Send: a message handed over by a compose window waits a few seconds before it is
/// sent. Until then the main window offers Undo, which brings the compose window back.
@MainActor
@Observable
final class SendQueue {
    struct Pending: Identifiable {
        let id = UUID()
        let compose: ComposeModel
        let message: OutgoingMessage
        let accountID: UUID
        var subject: String { message.subject }
    }

    struct Failure: Identifiable {
        let id = UUID()
        let compose: ComposeModel
        let subject: String
        let message: String
    }

    /// Messages waiting out the undo delay, oldest first.
    private(set) var pending: [Pending] = []
    /// The latest failed send; the main window shows it with "Show Message".
    var failure: Failure?

    @ObservationIgnored private let outbox: any MailOutbox
    @ObservationIgnored private var timers: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var deliveries: [UUID: Task<Failure?, Never>] = [:]

    static let undoDelay = Duration.seconds(5)

    init(outbox: any MailOutbox) {
        self.outbox = outbox
    }

    var isIdle: Bool { pending.isEmpty && deliveries.isEmpty }

    func enqueue(_ compose: ComposeModel, message: OutgoingMessage, accountID: UUID) {
        compose.handOff()
        let item = Pending(compose: compose, message: message, accountID: accountID)
        pending.append(item)
        timers[item.id] = Task { [weak self] in
            try? await Task.sleep(for: Self.undoDelay)
            guard !Task.isCancelled else { return }
            self?.deliver(item.id)
        }
    }

    /// Takes a waiting message back; returns its compose model for a new window.
    func undo(_ id: UUID) -> ComposeModel? {
        guard let index = pending.firstIndex(where: { $0.id == id }) else { return nil }
        let item = pending.remove(at: index)
        timers.removeValue(forKey: id)?.cancel()
        item.compose.reclaim()
        return item.compose
    }

    /// Sends everything that is waiting right away and waits for every send in progress.
    /// Used when quitting. Returns the sends that failed.
    func flush() async -> [Failure] {
        for item in pending { deliver(item.id) }
        var failures: [Failure] = []
        for task in Array(deliveries.values) {
            if let failure = await task.value { failures.append(failure) }
        }
        return failures
    }

    private func deliver(_ id: UUID) {
        guard let index = pending.firstIndex(where: { $0.id == id }) else { return }
        let item = pending.remove(at: index)
        timers.removeValue(forKey: id)?.cancel()
        let outbox = outbox
        deliveries[id] = Task { [weak self] in
            // A draft save still running must finish first, so its copy can be deleted after.
            await item.compose.finishSaving()
            var result: Failure?
            do {
                try await outbox.send(item.message, from: item.accountID)
                await item.compose.deleteDraftAfterSending()
            } catch {
                let failure = Failure(compose: item.compose, subject: item.subject, message: error.localizedDescription)
                item.compose.reclaim(error: error.localizedDescription)
                self?.failure = failure
                result = failure
            }
            self?.deliveries[id] = nil
            return result
        }
    }
}
