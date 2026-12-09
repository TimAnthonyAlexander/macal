import Foundation
import NIOCore
import NIOPosix
import NIOSSL

/// Reads bytes from the server, splits them into lines and assembles replies. Lives on the
/// channel's event loop; `SMTPConnection` talks to it only through that loop.
final class SMTPReplyHandler: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer

    static let maxLineLength = 16 * 1024

    private var buffer = ByteBuffer()
    private var parser = SMTPReplyParser()
    private var replies = CircularBuffer<SMTPReply>()
    private var failure: SMTPError?
    private var waiter: (promise: EventLoopPromise<SMTPReply>, timeout: Scheduled<Void>)?
    private var context: ChannelHandlerContext?

    /// True if bytes arrived that no reply has consumed yet. Checked before STARTTLS so
    /// plaintext injected after the 220 can never be read as a TLS-protected reply.
    var hasUnconsumedInput: Bool {
        buffer.readableBytes > 0 || !replies.isEmpty || parser.hasPartialReply
    }

    func handlerAdded(context: ChannelHandlerContext) {
        self.context = context
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        self.context = nil
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard failure == nil else { return }
        var incoming = unwrapInboundIn(data)
        buffer.writeBuffer(&incoming)
        do {
            try drainLines()
        } catch {
            fail(error)
            context.close(promise: nil)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        fail(.connection("The server closed the connection."))
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        if let smtpError = error as? SMTPError {
            fail(smtpError)
        } else if error is NIOSSLError || error is BoringSSLError || error is NIOSSLExtraError {
            fail(.tls(String(describing: error)))
        } else {
            fail(.connection(String(describing: error)))
        }
        context.close(promise: nil)
    }

    /// The next reply, failing with `.timeout` after `timeout`.
    func nextReply(timeout: TimeAmount, eventLoop: any EventLoop) -> EventLoopFuture<SMTPReply> {
        if let reply = replies.popFirst() { return eventLoop.makeSucceededFuture(reply) }
        if let failure { return eventLoop.makeFailedFuture(failure) }
        precondition(waiter == nil, "only one reply may be awaited at a time")
        let promise = eventLoop.makePromise(of: SMTPReply.self)
        let scheduled = eventLoop.assumeIsolated().scheduleTask(in: timeout) { [self] in
            fail(.timeout)
            context?.close(promise: nil)
        }
        waiter = (promise, scheduled)
        return promise.futureResult
    }

    private func drainLines() throws(SMTPError) {
        while let newline = buffer.readableBytesView.firstIndex(of: UInt8(ascii: "\n")) {
            let length = newline - buffer.readerIndex
            guard var bytes = buffer.readBytes(length: length) else { break }
            buffer.moveReaderIndex(forwardBy: 1)
            if bytes.last == UInt8(ascii: "\r") { bytes.removeLast() }
            guard bytes.count <= Self.maxLineLength else { throw .protocolViolation("reply line too long") }
            if let reply = try parser.feed(String(decoding: bytes, as: UTF8.self)) {
                deliver(reply)
            }
        }
        guard buffer.readableBytes <= Self.maxLineLength else { throw .protocolViolation("reply line too long") }
        buffer.discardReadBytes()
    }

    private func deliver(_ reply: SMTPReply) {
        if let waiter {
            self.waiter = nil
            waiter.timeout.cancel()
            waiter.promise.succeed(reply)
        } else {
            replies.append(reply)
        }
    }

    private func fail(_ error: SMTPError) {
        if failure == nil { failure = error }
        if let waiter {
            self.waiter = nil
            waiter.timeout.cancel()
            waiter.promise.fail(failure ?? error)
        }
    }
}

/// One SMTP connection: write commands, read replies, upgrade with STARTTLS.
/// Used from a single task; not shared.
final class SMTPConnection {
    let channel: any Channel
    private let handler: NIOLoopBound<SMTPReplyHandler>
    private(set) var isSecure: Bool

    private init(channel: any Channel, handler: NIOLoopBound<SMTPReplyHandler>, isSecure: Bool) {
        self.channel = channel
        self.handler = handler
        self.isSecure = isSecure
    }

    /// Connects, wrapping the socket in TLS from the first byte when `tls` is given.
    static func connect(
        host: String, port: Int, tls: NIOSSLContext?, connectTimeout: TimeAmount
    ) async throws -> SMTPConnection {
        let serverHostname = sniHostname(for: host)
        let bootstrap = ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .connectTimeout(connectTimeout)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    if let tls {
                        try channel.pipeline.syncOperations.addHandler(
                            NIOSSLClientHandler(context: tls, serverHostname: serverHostname)
                        )
                    }
                    try channel.pipeline.syncOperations.addHandler(SMTPReplyHandler())
                }
            }
        let channel: any Channel
        do {
            channel = try await bootstrap.connect(host: host, port: port).get()
        } catch ChannelError.connectTimeout {
            throw SMTPError.timeout
        } catch let error as SMTPError {
            throw error
        } catch {
            throw SMTPError.connection(String(describing: error))
        }
        let handler = try await channel.eventLoop.submit {
            NIOLoopBound(try channel.pipeline.syncOperations.handler(type: SMTPReplyHandler.self), eventLoop: channel.eventLoop)
        }.get()
        return SMTPConnection(channel: channel, handler: handler, isSecure: tls != nil)
    }

    /// SNI and certificate host name; `nil` for IP literals, which NIOSSL refuses as SNI.
    static func sniHostname(for host: String) -> String? {
        (try? SocketAddress(ipAddress: host, port: 0)) == nil ? host : nil
    }

    func readReply(timeout: TimeAmount) async throws -> SMTPReply {
        let handler = self.handler
        let eventLoop = channel.eventLoop
        return try await eventLoop.flatSubmit {
            handler.value.nextReply(timeout: timeout, eventLoop: eventLoop)
        }.get()
    }

    /// Writes one command line. The line must not contain CR or LF.
    func send(_ line: String) {
        precondition(!line.contains("\r") && !line.contains("\n"), "SMTP command contains a line break")
        var buffer = channel.allocator.buffer(capacity: line.utf8.count + 2)
        buffer.writeString(line)
        buffer.writeString("\r\n")
        channel.writeAndFlush(buffer, promise: nil)
    }

    func sendRaw(_ data: Data) {
        var buffer = channel.allocator.buffer(capacity: data.count)
        buffer.writeBytes(data)
        channel.writeAndFlush(buffer, promise: nil)
    }

    /// Sends a command and waits for its reply.
    func command(_ line: String, timeout: TimeAmount) async throws -> SMTPReply {
        send(line)
        return try await readReply(timeout: timeout)
    }

    /// Inserts TLS in front of the reply handler after the server's 220 to STARTTLS.
    func upgradeToTLS(context: NIOSSLContext, serverHostname: String?) async throws {
        let handler = self.handler
        let channel = self.channel
        try await channel.eventLoop.submit {
            guard !handler.value.hasUnconsumedInput else {
                throw SMTPError.protocolViolation("the server sent data after accepting STARTTLS")
            }
            try channel.pipeline.syncOperations.addHandler(
                NIOSSLClientHandler(context: context, serverHostname: serverHostname),
                position: .first
            )
        }.get()
        isSecure = true
    }

    /// Sends QUIT, waits briefly for 221, then closes. Never throws.
    func quit() async {
        if channel.isActive {
            _ = try? await command("QUIT", timeout: .seconds(5))
        }
        await close()
    }

    func close() async {
        try? await channel.close()
    }
}
