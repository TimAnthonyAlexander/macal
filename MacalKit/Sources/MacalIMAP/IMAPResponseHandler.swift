import Foundation
import NIOCore
import NIOIMAP
import NIOSSL

/// The result of one tagged command: every response the server sent while it ran, and the
/// tagged completion.
struct IMAPReply: Sendable {
    var responses: [Response]
    var state: TaggedResponse.State

    var text: ResponseText {
        switch state {
        case .ok(let text), .no(let text), .bad(let text): text
        }
    }

    var isOK: Bool {
        if case .ok = state { return true }
        return false
    }
}

/// What `IMAPConnection` writes into the channel.
enum IMAPRequest: Sendable {
    /// Wait for the server greeting.
    case greeting(timeout: TimeAmount, promise: EventLoopPromise<UntaggedStatus>)
    /// Send one tagged command and collect its responses. `saslResponses` answer AUTHENTICATE
    /// challenges in order; once they run out, challenges are answered with an empty line,
    /// which aborts a failed SASL exchange so the server sends its tagged NO. `streamLimit` is
    /// the most streamed FETCH section bytes (BODY[] etc.) the reply may carry in total.
    case command(
        TaggedCommand, saslResponses: [ByteBuffer], timeout: TimeAmount, streamLimit: Int,
        promise: EventLoopPromise<IMAPReply>
    )
    /// Send IDLE with `tag`. DONE goes out on the first EXISTS/EXPUNGE/FETCH/VANISHED, when
    /// `duration` has passed, or on `endIdle`; the promise completes with the tagged response.
    /// `timeout` is the inactivity timeout once DONE has been sent.
    case idle(Command.Tag, duration: TimeAmount, timeout: TimeAmount, promise: EventLoopPromise<IMAPReply>)
    /// Send DONE now if an IDLE is running and DONE has not gone out yet. Otherwise nothing.
    case endIdle
}

/// Sits behind `IMAPClientHandler`. Matches responses to the one running command, answers
/// SASL challenges, and fails the command when the server goes quiet for longer than the
/// timeout (an inactivity timeout, so large downloads that keep streaming are not cut off).
final class IMAPResponseHandler: ChannelDuplexHandler {
    typealias InboundIn = Response
    typealias OutboundIn = IMAPRequest
    typealias OutboundOut = IMAPClientHandler.Message

    private struct Running {
        var tag: Command.Tag
        var isLogout: Bool
        var promise: EventLoopPromise<IMAPReply>
        var responses: [Response] = []
        var saslResponses: [ByteBuffer]
        var idle: Idle?
        var streamLimit: Int
        var streamedBytes = 0
        /// The streamed section being received. Its bytes are collected into this one buffer
        /// (sized from the announced length) and stored as a single `streamingBytes` response
        /// at `streamingEnd`, instead of one response per network read.
        var stream: ByteBuffer?
    }

    private struct Idle {
        var timeout: TimeAmount
        var doneSent = false
        var deadline: Scheduled<Void>?
    }

    private var greeting: UntaggedStatus?
    private var greetingPromise: EventLoopPromise<UntaggedStatus>?
    private var running: Running?
    private var failure: IMAPError?

    private var timeout: TimeAmount = .seconds(30)
    private var lastActivity = NIODeadline.now()
    private var timer: Scheduled<Void>?

    // MARK: - Inbound

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let response = unwrapInboundIn(data)
        lastActivity = .now()

        switch response {
        case .untagged(.conditionalState(let status)) where greeting == nil && running == nil:
            greeting = status
            greetingPromise?.succeed(status)
            greetingPromise = nil
            stopTimer()

        case .tagged(let tagged):
            guard let current = running, current.tag == tagged.tag else { return }
            running = nil
            stopTimer()
            current.idle?.deadline?.cancel()
            current.promise.succeed(IMAPReply(responses: current.responses, state: tagged.state))

        case .fatal(let text):
            if let current = running, current.isLogout {
                running = nil
                stopTimer()
                current.promise.succeed(IMAPReply(responses: current.responses, state: .ok(text)))
            } else {
                fail(.connectionClosed(text.text))
            }

        case .authenticationChallenge:
            guard running != nil else { return }
            running?.responses.append(response)
            let answer = running!.saslResponses.isEmpty ? ByteBuffer() : running!.saslResponses.removeFirst()
            context.writeAndFlush(wrapOutboundOut(.part(.continuationResponse(answer))), promise: nil)

        case .fetch(.streamingBegin(_, let byteCount)):
            guard let limit = running?.streamLimit, let streamed = running?.streamedBytes else { return }
            let total = streamed + byteCount
            guard byteCount >= 0, total <= limit else {
                // Checked against the announced length before any byte is buffered, so a
                // server cannot make a command allocate more than its limit.
                fail(.protocolError("The server sent a \(byteCount)-byte literal; at most \(limit - streamed) bytes are accepted here."))
                context.close(promise: nil)
                return
            }
            running?.streamedBytes = total
            running?.responses.append(response)
            running?.stream = context.channel.allocator.buffer(capacity: byteCount)

        case .fetch(.streamingBytes(var bytes)):
            running?.stream?.writeBuffer(&bytes)

        case .fetch(.streamingEnd):
            guard running != nil else { return }
            if let stream = running?.stream {
                running?.stream = nil
                running?.responses.append(.fetch(.streamingBytes(stream)))
            }
            running?.responses.append(response)

        default:
            running?.responses.append(response)
            if running?.idle != nil, Self.isMailboxChange(response) {
                endIdle(context: context)
            }
        }
    }

    /// EXISTS, EXPUNGE, VANISHED or FETCH: something in the selected folder changed.
    static func isMailboxChange(_ response: Response) -> Bool {
        switch response {
        case .untagged(.mailboxData(.exists)),
             .untagged(.messageData(.expunge)),
             .untagged(.messageData(.vanished)),
             .fetch(.start), .fetch(.startUID):
            true
        default:
            false
        }
    }

    private func endIdle(context: ChannelHandlerContext) {
        guard var current = running, var idle = current.idle, !idle.doneSent else { return }
        idle.doneSent = true
        idle.deadline?.cancel()
        idle.deadline = nil
        current.idle = idle
        running = current
        // The client handler holds DONE back until the server's "+" if that has not come yet.
        context.writeAndFlush(wrapOutboundOut(.part(.idleDone)), promise: nil)
        startTimer(context: context, timeout: idle.timeout)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        fail(Self.map(error))
        context.close(promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        fail(.connectionClosed("The connection was closed."))
        context.fireChannelInactive()
    }

    // MARK: - Outbound

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        switch unwrapOutboundIn(data) {
        case .greeting(let timeout, let greetingPromise):
            promise?.succeed()
            if let failure {
                greetingPromise.fail(failure)
            } else if let greeting {
                greetingPromise.succeed(greeting)
            } else {
                self.greetingPromise = greetingPromise
                startTimer(context: context, timeout: timeout)
            }

        case .command(let command, let saslResponses, let timeout, let streamLimit, let replyPromise):
            if let failure {
                replyPromise.fail(failure)
                promise?.fail(failure)
                return
            }
            guard running == nil else {
                let error = IMAPError.protocolError("A command is already running.")
                replyPromise.fail(error)
                promise?.fail(error)
                return
            }
            running = Running(
                tag: command.tag,
                isLogout: command.command == .logout,
                promise: replyPromise,
                saslResponses: saslResponses,
                streamLimit: streamLimit
            )
            startTimer(context: context, timeout: timeout)
            let writePromise = context.eventLoop.makePromise(of: Void.self)
            writePromise.futureResult.whenFailure { error in
                replyPromise.fail(Self.map(error))
            }
            writePromise.futureResult.cascade(to: promise)
            context.write(wrapOutboundOut(.part(.tagged(command))), promise: writePromise)

        case .idle(let tag, let duration, let timeout, let replyPromise):
            if let failure {
                replyPromise.fail(failure)
                promise?.fail(failure)
                return
            }
            guard running == nil else {
                let error = IMAPError.protocolError("A command is already running.")
                replyPromise.fail(error)
                promise?.fail(error)
                return
            }
            // No inactivity timer while idling: the server may stay silent for the whole
            // duration. The deadline sends DONE, after which the normal timeout applies.
            let bound = NIOLoopBound((handler: self, context: context), eventLoop: context.eventLoop)
            let deadline = context.eventLoop.scheduleTask(in: duration) {
                bound.value.handler.endIdle(context: bound.value.context)
            }
            running = Running(
                tag: tag,
                isLogout: false,
                promise: replyPromise,
                saslResponses: [],
                idle: Idle(timeout: timeout, deadline: deadline),
                streamLimit: IMAPConnection.defaultStreamLimit
            )
            let writePromise = context.eventLoop.makePromise(of: Void.self)
            writePromise.futureResult.whenFailure { error in
                replyPromise.fail(Self.map(error))
            }
            writePromise.futureResult.cascade(to: promise)
            context.write(wrapOutboundOut(.part(.tagged(TaggedCommand(tag: tag, command: .idleStart)))), promise: writePromise)

        case .endIdle:
            promise?.succeed()
            endIdle(context: context)
        }
    }

    // MARK: - Failure and timeout

    private func fail(_ error: IMAPError) {
        if failure == nil { failure = error }
        stopTimer()
        if let current = running {
            running = nil
            current.idle?.deadline?.cancel()
            current.promise.fail(error)
        }
        if let pending = greetingPromise {
            greetingPromise = nil
            pending.fail(error)
        }
    }

    private func startTimer(context: ChannelHandlerContext, timeout: TimeAmount) {
        self.timeout = timeout
        lastActivity = .now()
        schedule(context: context, in: timeout)
    }

    private func schedule(context: ChannelHandlerContext, in delay: TimeAmount) {
        timer?.cancel()
        let bound = NIOLoopBound((handler: self, context: context), eventLoop: context.eventLoop)
        timer = context.eventLoop.scheduleTask(in: delay) {
            bound.value.handler.timerFired(context: bound.value.context)
        }
    }

    private func stopTimer() {
        timer?.cancel()
        timer = nil
    }

    private func timerFired(context: ChannelHandlerContext) {
        timer = nil
        guard running != nil || greetingPromise != nil else { return }
        let idle = NIODeadline.now() - lastActivity
        if idle < timeout {
            schedule(context: context, in: timeout - idle)
            return
        }
        let what = running.map { "command \($0.tag.description)" } ?? "greeting"
        fail(.timeout(what))
        context.close(promise: nil)
    }

    static func map(_ error: Error) -> IMAPError {
        if let error = error as? IMAPError { return error }
        if error is NIOSSLError || error is NIOSSLExtraError || error is BoringSSLError {
            return .tlsFailed(String(describing: error))
        }
        if let error = error as? ChannelError {
            switch error {
            case .ioOnClosedChannel, .alreadyClosed, .eof, .outputClosed:
                return .connectionClosed("The connection was closed.")
            case .connectTimeout:
                return .connectionFailed("Connection timed out.")
            default:
                return .connectionFailed(String(describing: error))
            }
        }
        let description = String(describing: error)
        return .protocolError(description.count > 300 ? String(description.prefix(300)) + "…" : description)
    }
}
