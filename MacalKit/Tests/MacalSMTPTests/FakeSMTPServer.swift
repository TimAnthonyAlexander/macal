import Foundation
import NIOCore
import NIOPosix
import NIOSSL
import Synchronization

/// Self-signed certificate for "localhost" / 127.0.0.1, valid until 2126. Test use only;
/// the key protects nothing.
enum TestCertificate {
    static let certificatePEM = """
    -----BEGIN CERTIFICATE-----
    MIIBlzCCAT6gAwIBAgIUYK1r2TSF8w9ZoOd6iG5LfZYl8gwwCgYIKoZIzj0EAwIw
    FDESMBAGA1UEAwwJbG9jYWxob3N0MCAXDTI2MTIwOTE0MTUzOFoYDzIxMjYxMTE1
    MTQxNTM4WjAUMRIwEAYDVQQDDAlsb2NhbGhvc3QwWTATBgcqhkjOPQIBBggqhkjO
    PQMBBwNCAAQ+NzSIuWn4Sgh+gCWCSZpAA6etndG2i9uDGJtY+16YXx/Rkf2oCXld
    8mO4WhAyE3OTHYInb1/HAmFNjw3c275Yo2wwajAdBgNVHQ4EFgQU//9GKB5k0hAg
    FCEiIhiY4oXj/jEwHwYDVR0jBBgwFoAU//9GKB5k0hAgFCEiIhiY4oXj/jEwGgYD
    VR0RBBMwEYIJbG9jYWxob3N0hwR/AAABMAwGA1UdEwEB/wQCMAAwCgYIKoZIzj0E
    AwIDRwAwRAIgDpr1wigMjHPSdQ5Y0KFG+KC+VcjUZHNGrgl1FgfTje4CIBjpZ2K9
    Jm1KDtNPndYgnw6CKJgWXT3b55LfCJJXS7nD
    -----END CERTIFICATE-----
    """

    static let privateKeyPEM = """
    -----BEGIN PRIVATE KEY-----
    MIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBG0wawIBAQQgTvR4pz25XVi35cFN
    Rb5ZDyOuFUyEMJTkBmq4Ge8CFMahRANCAAQ+NzSIuWn4Sgh+gCWCSZpAA6etndG2
    i9uDGJtY+16YXx/Rkf2oCXld8mO4WhAyE3OTHYInb1/HAmFNjw3c275Y
    -----END PRIVATE KEY-----
    """

    static func certificate() throws -> NIOSSLCertificate {
        try NIOSSLCertificate(bytes: Array(certificatePEM.utf8), format: .pem)
    }

    static func serverContext() throws -> NIOSSLContext {
        let key = try NIOSSLPrivateKey(bytes: Array(privateKeyPEM.utf8), format: .pem)
        let configuration = TLSConfiguration.makeServerConfiguration(
            certificateChain: [.certificate(try certificate())], privateKey: .privateKey(key)
        )
        return try NIOSSLContext(configuration: configuration)
    }

    /// Client TLS settings that trust only the test certificate.
    static func clientConfiguration() throws -> TLSConfiguration {
        var configuration = TLSConfiguration.makeClientConfiguration()
        configuration.trustRoots = .certificates([try certificate()])
        return configuration
    }
}

/// What the fake server says. Defaults model a typical submission server.
struct FakeSMTPBehavior: Sendable {
    var greeting: [String] = ["220 fake.test ESMTP ready"]
    var extensions: [String] = ["SIZE 10000000", "8BITMIME", "AUTH PLAIN LOGIN XOAUTH2", "SMTPUTF8", "ENHANCEDSTATUSCODES"]
    var offerStartTLS = false
    var implicitTLS = false
    var username = "me@fake.test"
    var password = "correct horse"
    var accessToken = "good-token"
    var rejectedRecipients: Set<String> = []
    /// Overrides the default reply for a command line with raw reply lines (code and
    /// separator included); return `nil` to use the default.
    var override: @Sendable (String) -> [String]? = { _ in nil }
}

/// Everything the client sent, for assertions.
final class FakeSMTPRecorder: Sendable {
    private let state = Mutex<(lines: [String], messages: [Data])>(([], []))

    var lines: [String] { state.withLock { $0.lines } }
    var messages: [Data] { state.withLock { $0.messages } }

    func record(line: String) { state.withLock { $0.lines.append(line) } }
    func record(message: Data) { state.withLock { $0.messages.append(message) } }
}

/// An in-process SMTP server on 127.0.0.1 driven by `FakeSMTPBehavior`.
final class FakeSMTPServer: Sendable {
    let recorder: FakeSMTPRecorder
    let port: Int
    private let channel: any Channel

    private init(channel: any Channel, port: Int, recorder: FakeSMTPRecorder) {
        self.channel = channel
        self.port = port
        self.recorder = recorder
    }

    static func start(_ behavior: FakeSMTPBehavior = FakeSMTPBehavior()) async throws -> FakeSMTPServer {
        let recorder = FakeSMTPRecorder()
        let tls = try TestCertificate.serverContext()
        let channel = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { child in
                child.eventLoop.makeCompletedFuture {
                    if behavior.implicitTLS {
                        try child.pipeline.syncOperations.addHandler(NIOSSLServerHandler(context: tls))
                    }
                    try child.pipeline.syncOperations.addHandler(
                        FakeSMTPHandler(behavior: behavior, recorder: recorder, tls: tls)
                    )
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        return FakeSMTPServer(channel: channel, port: channel.localAddress?.port ?? 0, recorder: recorder)
    }

    func stop() async {
        try? await channel.close()
    }
}

private final class FakeSMTPHandler: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private enum Mode {
        case command
        case loginUsername
        case loginPassword(String)
        case xoauth2ErrorAck
        case data(Data)
    }

    private let behavior: FakeSMTPBehavior
    private let recorder: FakeSMTPRecorder
    private let tls: NIOSSLContext
    private var buffer = Data()
    private var mode = Mode.command
    private var tlsActive: Bool

    init(behavior: FakeSMTPBehavior, recorder: FakeSMTPRecorder, tls: NIOSSLContext) {
        self.behavior = behavior
        self.recorder = recorder
        self.tls = tls
        self.tlsActive = behavior.implicitTLS
    }

    func channelActive(context: ChannelHandlerContext) {
        if !behavior.greeting.isEmpty { reply(behavior.greeting, context: context) }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var incoming = unwrapInboundIn(data)
        buffer.append(contentsOf: incoming.readBytes(length: incoming.readableBytes) ?? [])
        while let newline = buffer.firstIndex(of: UInt8(ascii: "\n")) {
            let rawLine = buffer[buffer.startIndex...newline]
            buffer = Data(buffer[(newline + 1)...])
            handle(rawLine: Data(rawLine), context: context)
        }
    }

    private func handle(rawLine: Data, context: ChannelHandlerContext) {
        var lineBytes = rawLine.dropLast()
        if lineBytes.last == UInt8(ascii: "\r") { lineBytes = lineBytes.dropLast() }
        let line = String(decoding: lineBytes, as: UTF8.self)

        if case .data(var message) = mode {
            if line == "." {
                recorder.record(message: message)
                mode = .command
                reply(["250 2.0.0 Ok: queued"], context: context)
            } else {
                message.append(rawLine)
                mode = .data(message)
            }
            return
        }

        recorder.record(line: line)
        if let custom = behavior.override(line) {
            let text = custom.map { $0 + "\r\n" }.joined()
            context.writeAndFlush(wrapOutboundOut(ByteBuffer(string: text)), promise: nil)
            return
        }

        switch mode {
        case .loginUsername:
            mode = .loginPassword(decode(line))
            reply(["334 UGFzc3dvcmQ6"], context: context)
            return
        case .loginPassword(let username):
            mode = .command
            let ok = username == behavior.username && decode(line) == behavior.password
            reply([ok ? "235 2.7.0 Authentication successful" : "535 5.7.8 Bad credentials"], context: context)
            return
        case .xoauth2ErrorAck:
            mode = .command
            reply(["535 5.7.3 Authentication unsuccessful"], context: context)
            return
        case .command, .data:
            break
        }

        let upper = line.uppercased()
        if upper.hasPrefix("EHLO ") {
            var extensions = behavior.extensions
            if behavior.offerStartTLS && !tlsActive { extensions.insert("STARTTLS", at: 0) }
            reply(["250 fake.test"] + extensions.map { "250 " + $0 }, context: context)
        } else if upper == "STARTTLS" {
            reply(["220 2.0.0 Ready to start TLS"], context: context)
            tlsActive = true
            try? context.pipeline.syncOperations.addHandler(NIOSSLServerHandler(context: tls), position: .first)
        } else if upper.hasPrefix("AUTH PLAIN ") {
            let ok = decode(String(line.dropFirst(11))) == "\u{0}\(behavior.username)\u{0}\(behavior.password)"
            reply([ok ? "235 2.7.0 Authentication successful" : "535 5.7.8 Bad credentials"], context: context)
        } else if upper == "AUTH LOGIN" {
            mode = .loginUsername
            reply(["334 VXNlcm5hbWU6"], context: context)
        } else if upper.hasPrefix("AUTH XOAUTH2 ") {
            let expected = "user=\(behavior.username)\u{1}auth=Bearer \(behavior.accessToken)\u{1}\u{1}"
            if decode(String(line.dropFirst(13))) == expected {
                reply(["235 2.7.0 Authentication successful"], context: context)
            } else {
                mode = .xoauth2ErrorAck
                let challenge = Data(#"{"status":"401","schemes":"bearer","scope":"https://mail.google.com/"}"#.utf8)
                reply(["334 " + challenge.base64EncodedString()], context: context)
            }
        } else if upper.hasPrefix("MAIL FROM:") {
            reply(["250 2.1.0 Ok"], context: context)
        } else if upper.hasPrefix("RCPT TO:<") {
            let address = String(line.dropFirst(9).prefix(while: { $0 != ">" }))
            if behavior.rejectedRecipients.contains(address) {
                reply(["550 5.1.1 <\(address)>: Recipient address rejected"], context: context)
            } else {
                reply(["250 2.1.5 Ok"], context: context)
            }
        } else if upper == "DATA" {
            mode = .data(Data())
            reply(["354 End data with <CR><LF>.<CR><LF>"], context: context)
        } else if upper == "QUIT" {
            reply(["221 2.0.0 Bye"], context: context)
            context.close(promise: nil)
        } else {
            reply(["502 5.5.2 Command not recognized"], context: context)
        }
    }

    private func decode(_ base64: String) -> String {
        Data(base64Encoded: base64).map { String(decoding: $0, as: UTF8.self) } ?? "<invalid base64>"
    }

    /// Writes one reply. `lines` start with the code ("250 text"); all but the last get the
    /// `-` continuation separator.
    private func reply(_ lines: [String], context: ChannelHandlerContext) {
        var text = ""
        for (index, line) in lines.enumerated() {
            let code = line.prefix(3)
            let rest = line.dropFirst(4)
            text += code + (index == lines.count - 1 ? " " : "-") + rest + "\r\n"
        }
        context.writeAndFlush(wrapOutboundOut(ByteBuffer(string: text)), promise: nil)
    }
}
