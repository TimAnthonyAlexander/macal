import Foundation
import MacalCore
import NIOCore
import NIOSSL

/// SMTP submission client on swift-nio + NIOSSL. Implicit TLS (465) and STARTTLS (587),
/// AUTH PLAIN / LOGIN / XOAUTH2. Never authenticates over an unencrypted connection.
public struct SMTPClient: MailSender {
    public struct Configuration: Sendable {
        public var connectTimeout: Duration
        /// Timeout for every reply except the final reply to DATA.
        public var replyTimeout: Duration
        /// Timeout for the reply after the message body (RFC 5321 suggests 10 minutes).
        public var dataTimeout: Duration
        /// EHLO argument. `nil` picks the host name if it is a valid FQDN, else an address literal.
        public var ehloDomain: String?

        /// Tests only: trust roots and other TLS settings for an in-process server.
        var tlsConfigurationOverride: TLSConfiguration?
        /// Tests only: no TLS at all, and AUTH allowed in the clear.
        var plaintextForTesting = false

        public init(
            connectTimeout: Duration = .seconds(30),
            replyTimeout: Duration = .seconds(60),
            dataTimeout: Duration = .seconds(600),
            ehloDomain: String? = nil
        ) {
            self.connectTimeout = connectTimeout
            self.replyTimeout = replyTimeout
            self.dataTimeout = dataTimeout
            self.ehloDomain = ehloDomain
        }
    }

    public var configuration: Configuration

    public init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
    }

    public func verify(account: MailAccount, credential: Credential) async throws {
        try await withSession(account: account, credential: credential) { _, _ in }
    }

    public func send(
        rawMessage: Data, from: String, recipients: [String], account: MailAccount, credential: Credential
    ) async throws {
        let sender = try SMTPEncoding.validatedPath(from)
        let paths = try recipients.map { address throws(SMTPError) in try SMTPEncoding.validatedPath(address) }
        guard !paths.isEmpty else { throw SMTPError.noRecipients }
        let normalized = SMTPEncoding.normalizeLineEndings(rawMessage)

        try await withSession(account: account, credential: credential) { connection, capabilities in
            try await transmit(
                normalized, from: sender, to: paths, capabilities: capabilities, connection: connection
            )
        }
    }

    // MARK: - Session

    private var replyTimeout: TimeAmount { TimeAmount(configuration.replyTimeout) }

    /// Connects, greets, secures, authenticates, runs `body`, and quits.
    private func withSession(
        account: MailAccount,
        credential: Credential,
        _ body: (SMTPConnection, SMTPCapabilities) async throws -> Void
    ) async throws {
        let endpoint = account.smtp
        let tlsContext = try makeTLSContext()
        let implicitTLS = endpoint.security == .tls && !configuration.plaintextForTesting
        let connection = try await SMTPConnection.connect(
            host: endpoint.host, port: endpoint.port,
            tls: implicitTLS ? tlsContext : nil,
            connectTimeout: TimeAmount(configuration.connectTimeout)
        )
        do {
            try Task.checkCancellation()
            let greeting = try await connection.readReply(timeout: replyTimeout)
            guard greeting.code == 220 else {
                throw SMTPError.rejected(command: "greeting", code: greeting.code, message: greeting.text)
            }
            var capabilities = try await ehlo(connection)

            if endpoint.security == .startTLS && !configuration.plaintextForTesting {
                guard capabilities.startTLS else { throw SMTPError.startTLSUnavailable }
                let reply = try await connection.command("STARTTLS", timeout: replyTimeout)
                guard reply.code == 220 else {
                    throw SMTPError.rejected(command: "STARTTLS", code: reply.code, message: reply.text)
                }
                try await connection.upgradeToTLS(
                    context: tlsContext, serverHostname: SMTPConnection.sniHostname(for: endpoint.host)
                )
                // Everything learned before TLS is discarded (RFC 3207 4.2).
                capabilities = try await ehlo(connection)
            }

            guard connection.isSecure || configuration.plaintextForTesting else {
                throw SMTPError.insecureConnection
            }
            try Task.checkCancellation()
            try await authenticate(
                connection, username: account.username, credential: credential, capabilities: capabilities
            )
            try await body(connection, capabilities)
            await connection.quit()
        } catch {
            await connection.quit()
            throw error
        }
    }

    private func makeTLSContext() throws -> NIOSSLContext {
        var tls = configuration.tlsConfigurationOverride ?? TLSConfiguration.makeClientConfiguration()
        if configuration.tlsConfigurationOverride == nil {
            tls.minimumTLSVersion = .tlsv12
        }
        do {
            return try NIOSSLContext(configuration: tls)
        } catch {
            throw SMTPError.tls(String(describing: error))
        }
    }

    private func ehlo(_ connection: SMTPConnection) async throws -> SMTPCapabilities {
        let domain = configuration.ehloDomain
            ?? SMTPEncoding.ehloDomain(hostName: SMTPEncoding.localHostName(), localAddress: connection.channel.localAddress)
        let reply = try await connection.command("EHLO \(domain)", timeout: replyTimeout)
        guard reply.code == 250 else {
            throw SMTPError.rejected(command: "EHLO", code: reply.code, message: reply.text)
        }
        return SMTPCapabilities(ehlo: reply)
    }

    // MARK: - AUTH

    private func authenticate(
        _ connection: SMTPConnection, username: String, credential: Credential, capabilities: SMTPCapabilities
    ) async throws {
        let mechanisms = capabilities.authMechanisms
        switch credential {
        case .password(let password):
            if mechanisms.contains("PLAIN") {
                let reply = try await connection.command(
                    "AUTH PLAIN " + SMTPEncoding.plainResponse(username: username, password: password),
                    timeout: replyTimeout
                )
                try await finishAuthentication(connection, reply: reply)
            } else if mechanisms.contains("LOGIN") {
                try await authenticateLogin(connection, username: username, password: password)
            } else {
                throw SMTPError.authenticationUnsupported(advertised: mechanisms)
            }
        case .oauth(let tokens):
            guard mechanisms.contains("XOAUTH2") else {
                throw SMTPError.authenticationUnsupported(advertised: mechanisms)
            }
            let reply = try await connection.command(
                "AUTH XOAUTH2 " + SMTPEncoding.xoauth2Response(username: username, accessToken: tokens.accessToken),
                timeout: replyTimeout
            )
            if reply.code == 334 {
                // The challenge is a base64 JSON error; an empty response ends the exchange.
                let detail = SMTPEncoding.decodeChallenge(reply.text)
                let final = try await connection.command("", timeout: replyTimeout)
                let message = [final.text, detail].filter { !$0.isEmpty }.joined(separator: " ")
                throw SMTPError.authenticationFailed(code: final.code, message: message)
            }
            try await finishAuthentication(connection, reply: reply)
        }
    }

    private func authenticateLogin(_ connection: SMTPConnection, username: String, password: String) async throws {
        var reply = try await connection.command("AUTH LOGIN", timeout: replyTimeout)
        guard reply.code == 334 else { return try await finishAuthentication(connection, reply: reply) }
        reply = try await connection.command(SMTPEncoding.base64(username), timeout: replyTimeout)
        guard reply.code == 334 else { return try await finishAuthentication(connection, reply: reply) }
        reply = try await connection.command(SMTPEncoding.base64(password), timeout: replyTimeout)
        try await finishAuthentication(connection, reply: reply)
    }

    /// Succeeds on 235. A stray 334 is cancelled with "*" (RFC 4954) before failing.
    private func finishAuthentication(_ connection: SMTPConnection, reply: SMTPReply) async throws {
        var reply = reply
        if reply.code == 334 {
            reply = try await connection.command("*", timeout: replyTimeout)
        }
        guard reply.code == 235 else {
            throw SMTPError.authenticationFailed(code: reply.code, message: reply.text)
        }
    }

    // MARK: - Mail transaction

    private func transmit(
        _ normalized: Data, from sender: String, to recipients: [String],
        capabilities: SMTPCapabilities, connection: SMTPConnection
    ) async throws {
        let nonASCIIAddress = ([sender] + recipients).contains { $0.utf8.contains { $0 >= 0x80 } }
        if nonASCIIAddress && !capabilities.smtpUTF8 { throw SMTPError.smtputf8Unsupported }
        if let limit = capabilities.maxSize, limit > 0, normalized.count > limit {
            throw SMTPError.messageTooLarge(size: normalized.count, limit: limit)
        }

        var parameters: [String] = []
        if capabilities.maxSize != nil { parameters.append("SIZE=\(normalized.count)") }
        // Without 8BITMIME the body is sent as is; every current submission server accepts it.
        if capabilities.eightBitMIME && SMTPEncoding.containsEightBit(normalized) {
            parameters.append("BODY=8BITMIME")
        }
        let utf8Headers = SMTPEncoding.containsEightBit(SMTPEncoding.headerSection(of: normalized))
        if capabilities.smtpUTF8 && (nonASCIIAddress || utf8Headers) { parameters.append("SMTPUTF8") }

        let mailFrom = (["MAIL FROM:<\(sender)>"] + parameters).joined(separator: " ")
        let mailReply = try await connection.command(mailFrom, timeout: replyTimeout)
        guard mailReply.code == 250 else {
            throw SMTPError.rejected(command: "MAIL FROM", code: mailReply.code, message: mailReply.text)
        }

        // Collect every rejection before giving up, so the user sees all bad addresses at once.
        // Nothing is sent if any recipient is refused (QUIT aborts the transaction).
        var rejections: [SMTPRecipientRejection] = []
        for recipient in recipients {
            let reply = try await connection.command("RCPT TO:<\(recipient)>", timeout: replyTimeout)
            if reply.code == 421 {
                throw SMTPError.rejected(command: "RCPT TO", code: reply.code, message: reply.text)
            }
            if reply.code != 250 && reply.code != 251 {
                rejections.append(SMTPRecipientRejection(recipient: recipient, code: reply.code, message: reply.text))
            }
        }
        guard rejections.isEmpty else { throw SMTPError.recipientsRejected(rejections) }

        let dataReply = try await connection.command("DATA", timeout: replyTimeout)
        guard dataReply.code == 354 else {
            throw SMTPError.rejected(command: "DATA", code: dataReply.code, message: dataReply.text)
        }
        connection.sendRaw(SMTPEncoding.dataPayload(for: normalized))
        let final = try await connection.readReply(timeout: TimeAmount(configuration.dataTimeout))
        guard final.code == 250 else {
            throw SMTPError.rejected(command: "DATA", code: final.code, message: final.text)
        }
    }
}
