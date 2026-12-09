import Foundation
import Network
import Synchronization

/// One-shot HTTP listener for the OAuth loopback redirect. Binds 127.0.0.1 and ::1 on the
/// same port (never other interfaces), answers the browser, and hands over the query of the
/// first request that carries the expected `state` plus a `code` or `error`.
final class LoopbackRedirectListener: Sendable {
    private struct State {
        var listeners: [NWListener] = []
        var continuation: CheckedContinuation<[String: String], any Error>?
        var result: Result<[String: String], any Error>?
    }

    private static let maxRequestSize = 16 * 1024

    private let expectedState: String
    private let queue = DispatchQueue(label: "de.timanthonyalexander.Macal.oauth-loopback")
    private let state = Mutex(State())

    init(expectedState: String) {
        self.expectedState = expectedState
    }

    /// Starts listening and returns the port.
    func start() async throws -> UInt16 {
        var lastError: (any Error)?
        for _ in 0..<5 {
            let v4 = try makeListener(host: .ipv4(.loopback), port: .any)
            let port: NWEndpoint.Port
            do {
                port = try await ready(v4)
            } catch {
                v4.cancel()
                lastError = error
                continue
            }
            // Browsers may resolve "localhost" to ::1 first, so listen there too, on the same port.
            let v6 = try makeListener(host: .ipv6(.loopback), port: port)
            do {
                _ = try await ready(v6)
                state.withLock { $0.listeners = [v4, v6] }
                return port.rawValue
            } catch {
                v6.cancel()
                // No IPv6 loopback at all: IPv4 alone is fine, browsers fall back to 127.0.0.1.
                if case NWError.posix(let code) = error, code == .EADDRNOTAVAIL {
                    state.withLock { $0.listeners = [v4] }
                    return port.rawValue
                }
                // The port is taken on ::1. Try another one.
                v4.cancel()
                lastError = error
            }
        }
        throw MicrosoftOAuthError.listenerFailed(lastError.map { String(describing: $0) } ?? "unknown")
    }

    /// Waits for the redirect. Cancelling the task ends the wait with `CancellationError`.
    func waitForRedirect() async throws -> [String: String] {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[String: String], any Error>) in
                let ready: Result<[String: String], any Error>? = state.withLock { state in
                    if let result = state.result { return result }
                    state.continuation = continuation
                    return nil
                }
                if let ready { continuation.resume(with: ready) }
            }
        } onCancel: {
            finish(.failure(CancellationError()))
        }
    }

    /// Ends the wait with `error` (used for the timeout). No effect once a result exists.
    func fail(_ error: any Error) {
        finish(.failure(error))
    }

    func stop() {
        let listeners = state.withLock { state in
            defer { state.listeners = [] }
            return state.listeners
        }
        listeners.forEach { $0.cancel() }
    }

    // MARK: - Private

    private func makeListener(host: NWEndpoint.Host, port: NWEndpoint.Port) throws -> NWListener {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: host, port: port)
        parameters.acceptLocalOnly = true
        // Network.framework refuses the same port on ::1 after 127.0.0.1 unless reuse is on.
        // A local process could then bind the port too, but it would still lack the PKCE
        // verifier needed to redeem an intercepted code.
        parameters.allowLocalEndpointReuse = true
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else {
                connection.cancel()
                return
            }
            self.handle(connection)
        }
        return listener
    }

    private func ready(_ listener: NWListener) async throws -> NWEndpoint.Port {
        let once = Mutex(false)
        return try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { state in
                let result: Result<NWEndpoint.Port, any Error>?
                switch state {
                case .ready:
                    result = listener.port.map { .success($0) } ?? .failure(MicrosoftOAuthError.listenerFailed("no port"))
                case .failed(let error):
                    result = .failure(error)
                case .waiting(let error):
                    result = .failure(error)
                case .cancelled:
                    result = .failure(MicrosoftOAuthError.listenerFailed("cancelled"))
                default:
                    result = nil
                }
                guard let result else { return }
                let first = once.withLock { done in
                    defer { done = true }
                    return !done
                }
                if first { continuation.resume(with: result) }
            }
            listener.start(queue: queue)
        }
    }

    private func finish(_ result: Result<[String: String], any Error>) {
        let continuation: CheckedContinuation<[String: String], any Error>? = state.withLock { state in
            guard state.result == nil else { return nil }
            state.result = result
            defer { state.continuation = nil }
            return state.continuation
        }
        continuation?.resume(with: result)
    }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        receive(on: connection, accumulated: Data())
    }

    private func receive(on connection: NWConnection, accumulated: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: Self.maxRequestSize) { [weak self] data, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }
            var buffer = accumulated
            if let data { buffer.append(data) }
            if buffer.firstRange(of: Data("\r\n\r\n".utf8)) != nil || isComplete || error != nil
                || buffer.count >= Self.maxRequestSize {
                self.respond(to: buffer, on: connection)
            } else {
                self.receive(on: connection, accumulated: buffer)
            }
        }
    }

    private func respond(to request: Data, on connection: NWConnection) {
        let requestLine = String(decoding: request.prefix(while: { $0 != UInt8(ascii: "\r") && $0 != UInt8(ascii: "\n") }), as: UTF8.self)
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2, parts[0] == "GET",
              let components = URLComponents(string: "http://localhost" + parts[1]),
              components.path.isEmpty || components.path == "/"
        else {
            send(status: "404 Not Found", message: "Not found.", on: connection)
            return
        }
        let items = components.queryItems ?? []
        let query = Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first })

        guard query["code"] != nil || query["error"] != nil else {
            send(status: "400 Bad Request", message: "This address only receives the Macal sign-in response.", on: connection)
            return
        }
        // A request with the wrong state did not come from this sign-in; keep waiting.
        guard query["state"] == expectedState else {
            send(status: "400 Bad Request", message: "This sign-in response does not belong to the current Macal sign-in.", on: connection)
            return
        }
        if query["error"] != nil {
            send(status: "200 OK", message: "Sign-in did not complete. You can close this tab and try again in Macal.", on: connection)
        } else {
            send(status: "200 OK", message: "Sign-in finished. You can close this tab and return to Macal.", on: connection)
        }
        finish(.success(query))
    }

    private func send(status: String, message: String, on connection: NWConnection) {
        let body = """
        <!DOCTYPE html><html><head><meta charset="utf-8"><title>Macal</title></head>\
        <body style="font: 15px -apple-system, sans-serif; padding: 40px">\(message)</body></html>
        """
        let response = "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\n"
            + "Content-Length: \(body.utf8.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n" + body
        connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
    }
}
