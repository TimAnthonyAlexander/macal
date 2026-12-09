import Foundation
import MacalCore
import NIOCore
import NIOPosix
import Synchronization
@testable import MacalIMAP

/// A scripted plain-text IMAP server on 127.0.0.1 for unit tests. It records every command it
/// receives (without the tag; literals stay as `{n}` / `{n+}` in the text and their bytes go
/// to `literals`) and answers from `respond`.
///
/// Built in: greeting, CAPABILITY, LOGIN, LOGOUT, NOOP, SELECT/EXAMINE (UIDVALIDITY 7),
/// IDLE/DONE. `respond` gets the command text and returns lines: lines starting with `*` or
/// `+` are sent as they are, anything else is the tagged completion and gets the tag in front.
/// Returning nil falls back to the built-in answer, or `OK done`.
final class FakeIMAPServer: Sendable {
    struct Received: Sendable {
        var command: String
        var literals: [Data]
    }

    struct Behavior: Sendable {
        var capabilities: String
        /// Lines sent after IDLE's "+", after `idlePushDelay`.
        var idlePush: [String] = []
        var idlePushDelay: TimeAmount = .milliseconds(200)
        var respond: @Sendable (String) -> [String]? = { _ in nil }
    }

    let port: Int
    private let channel: any Channel
    private let log: LogBox

    var received: [Received] { log.log.withLock { $0 } }
    var commands: [String] { received.map(\.command) }

    static func start(_ behavior: Behavior) async throws -> FakeIMAPServer {
        let box = LogBox()
        let channel = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { child in
                child.eventLoop.makeCompletedFuture {
                    try child.pipeline.syncOperations.addHandler(Connection(behavior: behavior, log: box))
                }
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        return FakeIMAPServer(port: channel.localAddress!.port!, channel: channel, log: box)
    }

    private init(port: Int, channel: any Channel, log: LogBox) {
        self.port = port
        self.channel = channel
        self.log = log
    }

    func stop() async {
        try? await channel.close().get()
    }

    var account: MailAccount {
        MailAccount(
            displayName: "Fake",
            emailAddress: "fake@example.com",
            username: "fake@example.com",
            auth: .password,
            imap: ServerEndpoint(host: "127.0.0.1", port: port, security: .tls),
            smtp: ServerEndpoint(host: "127.0.0.1", port: 1, security: .tls)
        )
    }

    func connect(allowsWrites: Bool) async throws -> IMAPConnection {
        try await IMAPConnection.connect(
            account: account,
            credential: .password("secret"),
            group: MultiThreadedEventLoopGroup.singleton,
            connectTimeout: .seconds(5),
            commandTimeout: .seconds(5),
            allowsWrites: allowsWrites,
            plainTextForTesting: true
        )
    }

    /// Commands after login, without CAPABILITY/LOGIN/LOGOUT.
    var sessionCommands: [String] {
        commands.filter { !["CAPABILITY", "LOGOUT"].contains($0) && !$0.hasPrefix("LOGIN ") }
    }

    // MARK: - Connection

    private final class LogBox: Sendable {
        let log = Mutex<[Received]>([])
    }

    private final class Connection: ChannelInboundHandler, @unchecked Sendable {
        typealias InboundIn = ByteBuffer
        typealias OutboundOut = ByteBuffer

        let behavior: Behavior
        let log: LogBox
        var buffer = ByteBuffer()
        var text = ""
        var literals: [Data] = []
        var pendingLiteral: Int?
        var idleTag: String?

        init(behavior: Behavior, log: LogBox) {
            self.behavior = behavior
            self.log = log
        }

        func channelActive(context: ChannelHandlerContext) {
            send(["* OK fake IMAP ready"], context: context)
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            var incoming = unwrapInboundIn(data)
            buffer.writeBuffer(&incoming)
            while true {
                if let count = pendingLiteral {
                    guard buffer.readableBytes >= count, let bytes = buffer.readBytes(length: count) else { return }
                    literals.append(Data(bytes))
                    pendingLiteral = nil
                    continue
                }
                guard let crlf = buffer.readableBytesView.firstRange(of: [13, 10]) else { return }
                let length = crlf.lowerBound - buffer.readerIndex
                let line = buffer.readString(length: length) ?? ""
                buffer.moveReaderIndex(forwardBy: 2)
                text += line
                if let match = line.firstMatch(of: /\{(\d+)(\+?)\}$/) {
                    pendingLiteral = Int(match.1)!
                    if match.2.isEmpty { send(["+ go ahead"], context: context) }
                    continue
                }
                let full = text
                text = ""
                let theseLiterals = literals
                literals = []
                handle(full, literals: theseLiterals, context: context)
            }
        }

        private func handle(_ line: String, literals: [Data], context: ChannelHandlerContext) {
            if line == "DONE" {
                log.log.withLock { $0.append(Received(command: "DONE", literals: [])) }
                if let tag = idleTag {
                    idleTag = nil
                    send(["\(tag) OK IDLE terminated"], context: context)
                }
                return
            }
            let parts = line.split(separator: " ", maxSplits: 1)
            let tag = String(parts.first ?? "")
            let command = parts.count > 1 ? String(parts[1]) : ""
            log.log.withLock { $0.append(Received(command: command, literals: literals)) }
            let verb = command.split(separator: " ").first.map { $0.uppercased() } ?? ""

            if verb != "CAPABILITY", verb != "LOGIN", verb != "LOGOUT", let lines = behavior.respond(command) {
                reply(lines, tag: tag, context: context)
                return
            }
            switch verb {
            case "CAPABILITY":
                reply(["* CAPABILITY \(behavior.capabilities)", "OK done"], tag: tag, context: context)
            case "LOGOUT":
                reply(["* BYE bye", "OK done"], tag: tag, context: context)
            case "SELECT":
                reply(["* 3 EXISTS", "* OK [UIDVALIDITY 7] ok", "OK [READ-WRITE] done"], tag: tag, context: context)
            case "EXAMINE":
                reply(["* 3 EXISTS", "* OK [UIDVALIDITY 7] ok", "OK [READ-ONLY] done"], tag: tag, context: context)
            case "STATUS":
                let mailbox = command.split(separator: " ").dropFirst().first.map(String.init) ?? "INBOX"
                reply(["* STATUS \(mailbox) (MESSAGES 3 UIDNEXT 10 UIDVALIDITY 7 UNSEEN 1)", "OK done"], tag: tag, context: context)
            case "IDLE":
                idleTag = tag
                send(["+ idling"], context: context)
                if !behavior.idlePush.isEmpty {
                    let push = behavior.idlePush
                    let bound = NIOLoopBound((handler: self, context: context), eventLoop: context.eventLoop)
                    context.eventLoop.scheduleTask(in: behavior.idlePushDelay) {
                        bound.value.handler.send(push, context: bound.value.context)
                    }
                }
            default:
                reply(["OK done"], tag: tag, context: context)
            }
        }

        private func reply(_ lines: [String], tag: String, context: ChannelHandlerContext) {
            send(lines.map { $0.hasPrefix("*") || $0.hasPrefix("+") ? $0 : "\(tag) \($0)" }, context: context)
        }

        func send(_ lines: [String], context: ChannelHandlerContext) {
            var out = context.channel.allocator.buffer(capacity: 256)
            for line in lines { out.writeString(line + "\r\n") }
            context.writeAndFlush(wrapOutboundOut(out), promise: nil)
        }
    }
}
