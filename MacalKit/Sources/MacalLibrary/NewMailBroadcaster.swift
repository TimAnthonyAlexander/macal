import Foundation
import MacalCore
import Synchronization

/// Hands new mail from the sync to every `NewMailSource.newMail()` subscriber.
final class NewMailBroadcaster: Sendable {
    private let subscribers = Mutex<[UUID: AsyncStream<[MessageSummary]>.Continuation]>([:])

    func stream() -> AsyncStream<[MessageSummary]> {
        let key = UUID()
        let (stream, continuation) = AsyncStream.makeStream(of: [MessageSummary].self)
        subscribers.withLock { $0[key] = continuation }
        continuation.onTermination = { [weak self] _ in
            self?.subscribers.withLock { _ = $0.removeValue(forKey: key) }
        }
        return stream
    }

    func publish(_ messages: [MessageSummary]) {
        let sorted = messages.sorted { ($0.date, $0.uid) < ($1.date, $1.uid) }
        subscribers.withLock { subscribers in
            for continuation in subscribers.values { continuation.yield(sorted) }
        }
    }
}
