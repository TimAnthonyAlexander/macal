import Foundation
import MacalCore
import NIOCore
import NIOIMAP

/// Everything one FETCH response carried for one message.
struct FetchedMessage: Sendable {
    var uid: UInt32?
    var flags: [Flag] = []
    /// True once a FLAGS item was seen (`flags` may legitimately be empty).
    var hasFlags = false
    var internalDate: ServerMessageDate?
    var size: Int?
    var envelope: Envelope?
    var bodyStructure: BodyStructure?
    /// Streamed sections (e.g. BODY[]), keyed by kind.
    var sections: [StreamingKind: ByteBuffer] = [:]
}

enum FetchAssembler {
    /// Groups the streamed FETCH parts of one command's responses into messages.
    static func messages(from responses: [Response]) -> [FetchedMessage] {
        var result: [FetchedMessage] = []
        var current: FetchedMessage?
        var streamingKind: StreamingKind?

        for response in responses {
            guard case .fetch(let part) = response else { continue }
            switch part {
            case .start:
                current = FetchedMessage()
            case .startUID(let uid):
                current = FetchedMessage(uid: uid.rawValue)
            case .simpleAttribute(let attribute):
                current?.apply(attribute)
            case .streamingBegin(let kind, _):
                streamingKind = kind
                current?.sections[kind] = ByteBuffer()
            case .streamingBytes(var bytes):
                // IMAPResponseHandler delivers each section as one buffer: take it as is
                // instead of copying it.
                if let kind = streamingKind, current != nil {
                    if current?.sections[kind]?.readableBytes ?? 0 == 0 {
                        current?.sections[kind] = bytes
                    } else {
                        current?.sections[kind]?.writeBuffer(&bytes)
                    }
                }
            case .streamingEnd:
                streamingKind = nil
            case .finish:
                if let message = current { result.append(message) }
                current = nil
            }
        }
        return result
    }
}

extension FetchedMessage {
    mutating func apply(_ attribute: MessageAttribute) {
        switch attribute {
        case .uid(let uid): self.uid = uid.rawValue
        case .flags(let flags):
            self.flags = flags
            hasFlags = true
        case .internalDate(let date): internalDate = date
        case .rfc822Size(let size): self.size = size
        case .envelope(let envelope): self.envelope = envelope
        case .body(.valid(let structure), _): bodyStructure = structure
        default: break
        }
    }

    func summary(accountID: UUID, folderPath: String, uidValidity: UInt32) -> MessageSummary? {
        guard let uid else { return nil }
        let envelope = envelope
        let headerDate = envelope?.date.flatMap { RFC5322Date.parse(String($0)) }
        let date = headerDate ?? internalDate.map(MessageMapping.date(from:)) ?? Date(timeIntervalSince1970: 0)
        return MessageSummary(
            accountID: accountID,
            folderPath: folderPath,
            uidValidity: uidValidity,
            uid: uid,
            messageID: envelope?.messageID.flatMap { MessageMapping.messageID(String($0)) },
            subject: envelope?.subject.map(MessageMapping.decodeHeader) ?? "",
            from: MessageMapping.addresses(envelope?.from ?? []),
            to: MessageMapping.addresses(envelope?.to ?? []),
            cc: MessageMapping.addresses(envelope?.cc ?? []),
            date: date,
            flags: MessageMapping.flags(flags),
            size: size ?? 0,
            hasAttachments: bodyStructure.map(MessageMapping.hasAttachments) ?? false
        )
    }
}

enum MessageMapping {
    static func decodeHeader(_ bytes: ByteBuffer) -> String {
        let raw = HeaderDecoding.decodeHeaderBytes(Data(bytes.readableBytesView))
        return HeaderDecoding.decodeEncodedWords(raw)
    }

    static func messageID(_ raw: String) -> String? {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("<") { value.removeFirst() }
        if value.hasSuffix(">") { value.removeLast() }
        value = value.trimmingCharacters(in: .whitespaces)
        return value.isEmpty ? nil : value
    }

    static func addresses(_ elements: [EmailAddressListElement]) -> [MacalCore.EmailAddress] {
        elements.flatMap { element -> [MacalCore.EmailAddress] in
            switch element {
            case .singleAddress(let address): address.macalAddress.map { [$0] } ?? []
            case .group(let group): group.children.compactMap(\.macalAddress)
            }
        }
    }

    static func flags(_ flags: [Flag]) -> MessageFlags {
        var result: MessageFlags = []
        for flag in flags {
            switch flag {
            case .seen: result.insert(.seen)
            case .answered: result.insert(.answered)
            case .flagged: result.insert(.flagged)
            case .deleted: result.insert(.deleted)
            case .draft: result.insert(.draft)
            default: break
            }
        }
        return result
    }

    static func date(from serverDate: ServerMessageDate) -> Date {
        let components = serverDate.components
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let utc = calendar.date(from: DateComponents(
            year: components.year, month: components.month, day: components.day,
            hour: components.hour, minute: components.minute, second: components.second
        )) ?? Date(timeIntervalSince1970: 0)
        return utc.addingTimeInterval(TimeInterval(-components.zoneMinutes * 60))
    }

    /// True when any part is a real attachment: an explicit `attachment` disposition, or a
    /// non-text, non-multipart leaf that is not an inline part referenced by Content-ID.
    /// Signatures (PGP, S/MIME) do not count. Attached messages count without descending into them.
    static func hasAttachments(_ structure: BodyStructure) -> Bool {
        switch structure {
        case .multipart(let multipart):
            return multipart.parts.contains(where: hasAttachments)
        case .singlepart(let part):
            let disposition = part.extension?.dispositionAndLanguage?.disposition
            if disposition?.kind == .attachment { return true }
            let mediaType = structure.mediaType
            let topLevel = String(mediaType.topLevel).lowercased()
            let subtype = String(mediaType.sub).lowercased()
            if topLevel == "text" || topLevel == "multipart" { return false }
            let signatureTypes = ["pgp-signature", "pkcs7-signature", "x-pkcs7-signature", "pgp-keys"]
            if topLevel == "application", signatureTypes.contains(subtype) { return false }
            if topLevel == "message", subtype == "delivery-status" || subtype == "disposition-notification" {
                return false
            }
            let hasContentID = !(part.fields.id ?? "").isEmpty
            let isInline = disposition == nil || disposition?.kind == .inline
            if hasContentID, isInline { return false }
            return true
        }
    }

    /// The part a message preview is read from: the first text/plain leaf that is not an
    /// attachment, else the first such text/html leaf. Attached messages are not entered.
    /// Nil when the message has no text part.
    static func previewPart(_ structure: BodyStructure) -> PreviewPart? {
        var html: PreviewPart?
        func visit(_ structure: BodyStructure, _ path: [Int]) -> PreviewPart? {
            switch structure {
            case .multipart(let multipart):
                for (index, child) in multipart.parts.enumerated() {
                    if let plain = visit(child, path + [index + 1]) { return plain }
                }
                return nil
            case .singlepart(let part):
                guard case .text(let text) = part.kind else { return nil }
                let subtype = String(text.mediaSubtype).lowercased()
                guard subtype == "plain" || subtype == "html" else { return nil }
                let disposition = part.extension?.dispositionAndLanguage?.disposition
                if disposition?.kind == .attachment { return nil }
                let name = disposition?.filename ?? parameter("name", in: part.fields.parameters)
                if let name, !name.isEmpty { return nil }
                let candidate = PreviewPart(
                    // A message that is not multipart has only part 1, its body.
                    section: path.isEmpty ? [1] : path,
                    encoding: part.fields.encoding.map { String($0) },
                    charset: parameter("charset", in: part.fields.parameters),
                    isHTML: subtype == "html",
                    size: part.fields.octetCount
                )
                if candidate.isHTML {
                    if html == nil { html = candidate }
                    return nil
                }
                return candidate
            }
        }
        return visit(structure, []) ?? html
    }

    /// A body parameter by name, ignoring the case servers send names in.
    private static func parameter<Parameters: Sequence>(
        _ name: String, in parameters: Parameters
    ) -> String? where Parameters.Element == (key: String, value: String) {
        parameters.first { $0.key.lowercased() == name }?.value
    }
}

/// The body part of a message that its preview is read from, as BODYSTRUCTURE describes it.
struct PreviewPart: Sendable, Hashable {
    /// The part number path, e.g. [1] or [1, 1].
    var section: [Int]
    /// Content-Transfer-Encoding, e.g. "BASE64".
    var encoding: String?
    var charset: String?
    var isHTML: Bool
    /// The encoded size of the part in bytes.
    var size: Int

    /// How many bytes of the part are fetched. Plain text needs few; HTML often starts with
    /// kilobytes of head and CSS before any text.
    var byteLimit: Int { isHTML ? 8_192 : 2_048 }
}

extension ByteBuffer {
    /// The readable bytes as `Data` that shares this buffer's storage, so a large message body
    /// is not held twice. The storage stays alive (and, being shared, is never written to
    /// again) until the `Data` is released.
    func dataWithoutCopy() -> Data {
        guard readableBytes > 0 else { return Data() }
        return withUnsafeReadableBytesWithStorageManagement { pointer, storage in
            _ = storage.retain()
            return Data(
                bytesNoCopy: UnsafeMutableRawPointer(mutating: pointer.baseAddress!),
                count: pointer.count,
                deallocator: .custom { _, _ in storage.release() }
            )
        }
    }
}

extension NIOIMAPCore.EmailAddress {
    var macalAddress: MacalCore.EmailAddress? {
        guard let mailbox else { return nil }
        let local = String(buffer: mailbox)
        let address = host.map { local + "@" + String(buffer: $0) } ?? local
        guard !address.isEmpty else { return nil }
        let name = personName.map(MessageMapping.decodeHeader)?.trimmingCharacters(in: .whitespaces)
        return MacalCore.EmailAddress(name: (name?.isEmpty ?? true) ? nil : name, address: address)
    }
}
