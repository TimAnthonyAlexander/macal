import AppKit
import Foundation
import MacalKit
import Observation
import UniformTypeIdentifiers

/// What a compose window was opened for.
enum ComposeRequest {
    /// A blank message from the given account (nil: the first account).
    case new(accountID: UUID?)
    case draft(DraftKind, of: MessageSummary)
    /// A message whose sending was undone or failed, back exactly as it was.
    case restored(ComposeModel)
}

struct ComposeAttachment: Identifiable, Hashable {
    let id = UUID()
    var filename: String
    var mimeType: String
    var data: Data
}

/// One recipient token.
struct Recipient: Identifiable, Hashable {
    let id = UUID()
    var address: EmailAddress

    var isValid: Bool { ComposeModel.isValid(address.address) }

    var name: String? {
        guard let name = address.name?.trimmingCharacters(in: .whitespaces), !name.isEmpty,
              name.caseInsensitiveCompare(address.address) != .orderedSame
        else { return nil }
        return name
    }

    var displayName: String { name ?? address.address }

    /// "Name <address>", names quoted where the address syntax needs it.
    var fullText: String { ComposeModel.format([address]) }

    /// Typed or pasted text as recipients; text that is not an address becomes an invalid token.
    static func parse(_ text: String) -> [Recipient] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let parsed = AddressListParser.parse(trimmed).filter { !$0.address.isEmpty }
        if parsed.isEmpty {
            return [Recipient(address: EmailAddress(name: nil, address: trimmed))]
        }
        return parsed.map { Recipient(address: $0) }
    }
}

/// One message being written: its fields, attachments, its saved draft, and handing it to
/// the send queue.
@MainActor
@Observable
final class ComposeModel {
    enum Phase: Equatable {
        case loading
        case editing
        /// Handed to the send queue; the window is closed. Undo brings it back to `.editing`.
        case queued
        /// The reply or forward draft could not be built; nothing to edit.
        case failedToLoad(String)
    }

    enum Kind {
        case new, reply, replyAll, forward

        var title: String {
            switch self {
            case .new: "New Message"
            case .reply: "Reply"
            case .replyAll: "Reply All"
            case .forward: "Forward"
            }
        }
    }

    private(set) var phase: Phase = .loading
    private(set) var kind: Kind = .new
    var accountID: UUID? {
        didSet { if accountID != oldValue { accountChanged() } }
    }
    var to: [Recipient] = [] { didSet { contentChanged() } }
    var cc: [Recipient] = [] { didSet { contentChanged() } }
    var bcc: [Recipient] = [] { didSet { contentChanged() } }
    /// Text typed in a recipient field and not yet turned into tokens.
    var toText = ""
    var ccText = ""
    var bccText = ""
    var subject = "" { didSet { if subject != oldValue { contentChanged() } } }
    var quoted: QuotedOriginal? { didSet { if quoted != oldValue { contentChanged() } } }
    var attachments: [ComposeAttachment] = [] { didSet { contentChanged() } }
    var showsCopyFields = false
    /// Shown inline above the fields: a send failure or an address problem.
    var error: String?
    /// The last draft save failed; shown quietly at the bottom of the window.
    private(set) var draftError: String?

    /// The body as edited. Not observed: the editor owns the live text and reports changes.
    @ObservationIgnored private(set) var body = NSAttributedString()
    /// Changes when `body` was replaced from here (loading, signature swap); the editor then reloads.
    private(set) var bodyRevision = 0

    @ObservationIgnored private(set) var draftHandle: DraftHandle?
    @ObservationIgnored private weak var app: AppModel?
    @ObservationIgnored private var inReplyTo: String?
    @ObservationIgnored private var references: [String] = []
    /// The signature block this model put at the end of the body; swapped on account change
    /// while the body still ends with it.
    @ObservationIgnored private var insertedSignature = ""
    @ObservationIgnored private var editCount = 0
    @ObservationIgnored private var savedEditCount = 0
    @ObservationIgnored private var autosaveTask: Task<Void, Never>?
    @ObservationIgnored private var saveChain: Task<Bool, Never>?
    @ObservationIgnored private(set) var isDiscarded = false

    static let autosaveDelay = Duration.seconds(10)

    var isEditable: Bool { phase == .editing }

    var isReply: Bool { kind == .reply || kind == .replyAll }

    /// Changes not yet saved as a draft.
    var needsSave: Bool { editCount != savedEditCount && !isDiscarded }

    var hasRecipients: Bool {
        !(to.isEmpty && cc.isEmpty && bcc.isEmpty)
            || ![toText, ccText, bccText].allSatisfy { $0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    var canSend: Bool { phase == .editing && accountID != nil && hasRecipients }

    // MARK: Loading

    func load(_ request: ComposeRequest, app: AppModel) async {
        guard phase == .loading else { return }
        self.app = app
        switch request {
        case .new(let accountID):
            self.accountID = accountID.flatMap { app.account(withID: $0)?.id } ?? app.accounts.first?.id
            kind = .new
            insertedSignature = Self.signatureBlock(for: self.accountID.flatMap(app.account(withID:)))
            replaceBody(RichTextController.attributed(insertedSignature))
            phase = .editing
        case .draft(let kind, let message):
            accountID = app.account(withID: message.accountID)?.id ?? app.accounts.first?.id
            self.kind = switch kind {
            case .reply: .reply
            case .replyAll: .replyAll
            case .forward: .forward
            }
            do {
                apply(try await app.outbox.draft(kind, of: message))
                phase = .editing
            } catch is CancellationError {
                return
            } catch {
                phase = .failedToLoad(error.localizedDescription)
            }
        case .restored:
            // The window adopts the restored model itself.
            phase = .editing
        }
        savedEditCount = editCount
    }

    private func apply(_ draft: OutgoingMessage) {
        to = draft.to.map { Recipient(address: $0) }
        cc = draft.cc.map { Recipient(address: $0) }
        bcc = draft.bcc.map { Recipient(address: $0) }
        showsCopyFields = !cc.isEmpty || !bcc.isEmpty
        subject = draft.subject
        quoted = draft.quoted
        insertedSignature = draft.body
        replaceBody(RichTextController.attributed(draft.body))
        attachments = draft.attachments.map {
            ComposeAttachment(filename: $0.filename, mimeType: $0.mimeType, data: $0.data)
        }
        inReplyTo = draft.inReplyTo
        references = draft.references
    }

    // MARK: Body and signature

    /// The editor reports every change here.
    func bodyEdited(_ text: NSAttributedString) {
        body = text
        contentChanged()
    }

    private func replaceBody(_ text: NSAttributedString) {
        body = text
        bodyRevision += 1
    }

    /// "\n\n-- \n" and the account's signature, or nothing.
    static func signatureBlock(for account: MailAccount?) -> String {
        guard let signature = account?.signature?.trimmingCharacters(in: .whitespacesAndNewlines),
              !signature.isEmpty
        else { return "" }
        return "\n\n-- \n" + signature
    }

    private func accountChanged() {
        guard phase == .editing else { return }
        swapSignature()
        contentChanged()
    }

    /// Replaces the signature at the end of the body with the new account's, unless the user
    /// changed it (the body no longer ends with the block that was inserted).
    private func swapSignature() {
        let replacement = Self.signatureBlock(for: accountID.flatMap { app?.account(withID: $0) })
        guard replacement != insertedSignature, body.string.hasSuffix(insertedSignature) else { return }
        let length = (body.string as NSString).length
        let oldLength = (insertedSignature as NSString).length
        let text = NSMutableAttributedString(attributedString: body)
        text.replaceCharacters(
            in: NSRange(location: length - oldLength, length: oldLength),
            with: RichTextController.attributed(replacement))
        insertedSignature = replacement
        replaceBody(text)
    }

    // MARK: Attachments

    func attach(_ urls: [URL]) {
        for url in urls {
            let name = url.lastPathComponent
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .contentTypeKey])
            if values?.isDirectory == true {
                error = "“\(name)” is a folder. Only files can be attached."
                continue
            }
            do {
                let data = try Data(contentsOf: url, options: .mappedIfSafe)
                let type = values?.contentType ?? UTType(filenameExtension: url.pathExtension)
                attachments.append(ComposeAttachment(
                    filename: name,
                    mimeType: type?.preferredMIMEType ?? "application/octet-stream",
                    data: data
                ))
            } catch {
                self.error = "Couldn’t attach “\(name)”: \(error.localizedDescription)"
            }
        }
    }

    func removeAttachment(_ id: UUID) {
        attachments.removeAll { $0.id == id }
    }

    // MARK: Sending

    /// Turns typed text into tokens, validates, and returns the message to send.
    /// On a problem, sets `error` and returns nil.
    func prepareToSend() -> (message: OutgoingMessage, accountID: UUID)? {
        guard phase == .editing else { return nil }
        commitTypedRecipients()
        error = nil
        guard let accountID, let account = app?.account(withID: accountID) else {
            error = "Choose an account to send from."
            return nil
        }
        for (field, list) in [("To", to), ("Cc", cc), ("Bcc", bcc)] {
            if let invalid = list.first(where: { !$0.isValid }) {
                error = "“\(invalid.address.address)” in \(field) is not a valid address."
                return nil
            }
        }
        guard hasRecipients else {
            error = "Add at least one recipient."
            return nil
        }
        return (outgoingMessage(from: account), accountID)
    }

    /// The window closes and the send queue owns the message; autosaving stops.
    func handOff() {
        phase = .queued
        autosaveTask?.cancel()
        autosaveTask = nil
    }

    /// Back from the send queue after Undo or a failed send.
    func reclaim(error: String? = nil) {
        phase = .editing
        self.error = error
    }

    private func commitTypedRecipients() {
        if !toText.trimmingCharacters(in: .whitespaces).isEmpty { to += Recipient.parse(toText) }
        if !ccText.trimmingCharacters(in: .whitespaces).isEmpty { cc += Recipient.parse(ccText) }
        if !bccText.trimmingCharacters(in: .whitespaces).isEmpty { bcc += Recipient.parse(bccText) }
        toText = ""
        ccText = ""
        bccText = ""
    }

    /// The message as written. Drafts keep only valid recipients, so a half-typed address
    /// never ends up in a header.
    private func outgoingMessage(from account: MailAccount) -> OutgoingMessage {
        func addresses(_ list: [Recipient]) -> [EmailAddress] {
            list.filter(\.isValid).map(\.address)
        }
        return OutgoingMessage(
            from: account.fromAddress,
            to: addresses(to), cc: addresses(cc), bcc: addresses(bcc),
            subject: subject.trimmingCharacters(in: .whitespacesAndNewlines),
            body: RichTextConverter.plainText(body),
            htmlBody: RichTextConverter.html(body),
            quoted: quoted,
            attachments: attachments.map {
                OutgoingAttachment(filename: $0.filename, mimeType: $0.mimeType, data: $0.data)
            },
            inReplyTo: inReplyTo,
            references: references
        )
    }

    // MARK: Drafts

    private func contentChanged() {
        guard phase == .editing else { return }
        editCount += 1
        scheduleAutosave()
    }

    private func scheduleAutosave() {
        guard autosaveTask == nil, !isDiscarded else { return }
        autosaveTask = Task { [weak self] in
            try? await Task.sleep(for: Self.autosaveDelay)
            guard !Task.isCancelled, let self else { return }
            autosaveTask = nil
            guard phase == .editing else { return }
            await saveDraft()
        }
    }

    /// Saves the current state to the Drafts folder when it changed since the last save.
    /// Saves run one after another. Returns false when saving failed.
    @discardableResult
    func saveDraft() async -> Bool {
        autosaveTask?.cancel()
        autosaveTask = nil
        let previous = saveChain
        let task = Task { [weak self] () -> Bool in
            _ = await previous?.value
            guard let self else { return false }
            return await performSave()
        }
        saveChain = task
        return await task.value
    }

    /// Waits for a save in progress.
    func finishSaving() async {
        _ = await saveChain?.value
    }

    private func performSave() async -> Bool {
        guard needsSave else { return true }
        guard let app, let accountID, let account = app.account(withID: accountID) else {
            draftError = "Choose an account to save the draft in."
            return false
        }
        let count = editCount
        let message = outgoingMessage(from: account)
        do {
            draftHandle = try await app.outbox.saveDraft(message, from: accountID, replacing: draftHandle)
            savedEditCount = count
            draftError = nil
            return true
        } catch {
            draftError = error.localizedDescription
            return false
        }
    }

    /// Delete Draft: nothing more is saved, and the saved copy is removed from the server.
    func discard() {
        isDiscarded = true
        autosaveTask?.cancel()
        autosaveTask = nil
        guard let app else { return }
        let chain = saveChain
        Task {
            _ = await chain?.value
            guard let handle = draftHandle else { return }
            do {
                try await app.outbox.deleteDraft(handle)
                draftHandle = nil
            } catch {
                app.showNotice("Couldn’t delete the draft: \(error.localizedDescription)")
            }
        }
    }

    /// After sending: the saved draft is no longer needed.
    func deleteDraftAfterSending() async {
        await finishSaving()
        guard let handle = draftHandle, let app else { return }
        try? await app.outbox.deleteDraft(handle)
        draftHandle = nil
    }

    // MARK: Addresses

    static func isValid(_ address: String) -> Bool {
        address.wholeMatch(of: /[^\s@<>(),;:"]+@[^\s@<>(),;:"]+\.[^\s@<>(),;:".]+/) != nil
    }

    /// Addresses as text, names quoted where the address syntax needs it.
    static func format(_ addresses: [EmailAddress]) -> String {
        addresses.map { address in
            guard let name = address.name?.trimmingCharacters(in: .whitespaces), !name.isEmpty,
                  name != address.address
            else { return address.address }
            let needsQuotes = name.contains { ",;:<>@\"()[].\\".contains($0) }
            let shown = needsQuotes
                ? "\"" + name.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
                : name
            return "\(shown) <\(address.address)>"
        }
        .joined(separator: ", ")
    }
}
