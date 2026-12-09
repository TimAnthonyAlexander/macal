import AppKit
import MacalKit
import SwiftUI

/// One message: header, attachments, and the body (HTML or plain text).
struct ReaderView: View {
    let message: MessageSummary
    let controller: MailController
    let pageScroll: PageScrollRequest

    @Environment(AppModel.self) private var model
    @State private var state: LoadState = .loading
    @State private var allowsRemoteContent = false
    /// The event created from a clicked date, open in the event view.
    @State private var createdEvent: CalendarEvent?
    @State private var showsCreatedEvent = false
    @State private var createError: CalendarStore.StoreError?
    @State private var lacksCalendarAccess = false

    private enum LoadState {
        case loading
        case loaded(MessageContent)
        case failed(String)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            MessageHeaderView(message: message, controller: controller)
            InvitationCard(message: message)
            if case .loaded(let content) = state {
                let attachments = visibleAttachments(of: content)
                if !attachments.isEmpty {
                    Divider().padding(.horizontal, 20)
                    AttachmentListView(message: message, attachments: attachments)
                }
                if let html = content.html, !allowsRemoteContent, MessageHTML.hasRemoteContent(html) {
                    remoteContentBar
                }
            }
            Divider()
            bodyView
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .popover(isPresented: $showsCreatedEvent, attachmentAnchor: .point(.top), arrowEdge: .top) {
                    if let createdEvent {
                        EventView(
                            event: createdEvent, selectsTitle: true,
                            onSaved: { self.createdEvent = $0 },
                            onClose: { showsCreatedEvent = false }
                        )
                    }
                }
        }
        // Subject and actions sit in the toolbar band, like the list title next to them.
        .ignoresSafeArea(.container, edges: model.isSidebarVisible ? .top : [])
        .task(id: message.id) {
            state = .loading
            allowsRemoteContent = false
            do {
                state = .loaded(try await model.library.content(of: message))
            } catch is CancellationError {
            } catch {
                state = .failed(error.localizedDescription)
            }
        }
        .alert(
            createError?.title ?? "",
            isPresented: Binding(get: { createError != nil }, set: { if !$0 { createError = nil } }),
            presenting: createError
        ) { _ in
            Button("OK") {}
        } message: { error in
            Text(error.message)
        }
        .alert("No Calendar Access", isPresented: $lacksCalendarAccess) {
            Button("Open System Settings") { model.calendarStore.openPrivacySettings() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Allow Macal to use your calendars in System Settings under Privacy & Security > Calendars.")
        }
    }

    /// Creates an event for a clicked date right away and opens it in the event view, as a
    /// double click in the calendar does. A time the user offered this sender in the message
    /// this one answers becomes that exact slot.
    private func openEvent(for link: DateLink) {
        let message = message
        Task {
            let store = model.calendarStore
            if store.access == .notDetermined { await store.requestAccess() }
            guard store.access == .granted else {
                lacksCalendarAccess = true
                return
            }
            var offered: [DateInterval] = []
            if link.hasTime, let library = model.library as? GRDBMailLibrary {
                offered = await library.ownTextsAnswered(by: message).flatMap(OfferedSlots.ranges(inSentText:))
            }
            let suggestion = OfferedSlots.suggestedEvent(
                for: link, subject: message.subject, sender: message.from.first.map(Self.senderText) ?? "",
                offered: offered, slotMinutes: AvailabilitySettings(defaults: .standard).slotMinutes,
                calendar: .autoupdatingCurrent)
            if let event = store.createEvent(for: suggestion) {
                createdEvent = event
                showsCreatedEvent = true
            } else {
                createError = store.error
                store.error = nil
            }
        }
    }

    /// "Anna Example <anna@example.com>", or the address alone.
    private static func senderText(_ address: EmailAddress) -> String {
        guard let name = address.name?.trimmingCharacters(in: .whitespaces), !name.isEmpty else { return address.address }
        return "\(name) <\(address.address)>"
    }

    @ViewBuilder
    private var bodyView: some View {
        switch state {
        case .loading:
            ProgressView()
                .controlSize(.small)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let message):
            CalmMessage(title: "Couldn’t Load Message", detail: message)
        case .loaded(let content):
            if let html = content.html {
                HTMLMessageView(
                    documentID: message.id,
                    html: html,
                    allowsRemoteContent: allowsRemoteContent,
                    pageScroll: pageScroll,
                    resolveInlineImage: inlineImageResolver(content),
                    onDate: openEvent(for:)
                )
            } else if let text = content.plainText, !text.isEmpty {
                PlainTextMessageView(text: text, pageScroll: pageScroll, onDate: openEvent(for:))
            } else {
                CalmMessage(detail: "This message has no text.")
            }
        }
    }

    private var remoteContentBar: some View {
        HStack(spacing: 10) {
            Text("Remote content is blocked.")
                .foregroundStyle(.secondary)
            Button("Load Remote Content") { allowsRemoteContent = true }
                .controlSize(.small)
            Spacer()
        }
        .font(.callout)
        .padding(.horizontal, 20)
        .padding(.bottom, 10)
    }

    /// Everything except inline parts the HTML actually shows via cid:.
    private func visibleAttachments(of content: MessageContent) -> [IndexedAttachment] {
        let html = content.html?.lowercased() ?? ""
        return content.attachments.enumerated().compactMap { index, info in
            if info.mimeType == "text/calendar", info.filename == nil { return nil }  // shown by InvitationCard
            if info.isInline, let cid = info.contentID, html.contains("cid:\(cid.lowercased())") {
                return nil
            }
            return IndexedAttachment(index: index, info: info)
        }
    }

    private func inlineImageResolver(_ content: MessageContent) -> HTMLMessageView.InlineImageResolver {
        let library = model.library
        let message = message
        let attachments = content.attachments
        return { contentID in
            guard let index = attachments.firstIndex(where: {
                $0.contentID?.caseInsensitiveCompare(contentID) == .orderedSame
            }) else { return nil }
            guard let data = try? await library.attachmentData(of: message, index: index) else { return nil }
            return (data, attachments[index].mimeType)
        }
    }
}

struct IndexedAttachment: Identifiable {
    let index: Int
    let info: AttachmentInfo
    var id: Int { index }
}

private struct MessageHeaderView: View {
    let message: MessageSummary
    let controller: MailController

    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // The buttons sit beside the subject; in a narrow reader they get their own row above it.
            let layout = isWide
                ? AnyLayout(HStackLayout(alignment: .top, spacing: 16))
                : AnyLayout(VStackLayout(alignment: .trailing, spacing: 6))
            layout {
                if !isWide { actionBar }
                Text(message.subject.isEmpty ? "No Subject" : message.subject)
                    .font(.title3.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if isWide { actionBar }
            }

            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 8, verticalSpacing: 3) {
                GridRow {
                    label("From")
                    HStack(alignment: .firstTextBaseline) {
                        addresses(message.from)
                        Spacer(minLength: 12)
                        Text(MailDate.headerLabel(for: message.date))
                            .foregroundStyle(.secondary)
                            .fixedSize()
                    }
                }
                if !message.to.isEmpty {
                    GridRow {
                        label("To")
                        addresses(message.to)
                    }
                }
                if !message.cc.isEmpty {
                    GridRow {
                        label("Cc")
                        addresses(message.cc)
                    }
                }
            }
        }
        .textSelection(.enabled)
        .padding(.horizontal, 20)
        .padding(.top, model.isSidebarVisible ? 22 : 14)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: Bool.self) { $0.size.width >= 620 } action: { isWide = $0 }
    }

    @State private var isWide = true

    private var actionBar: some View {
        MessageActionBar(controller: controller)
            .textSelection(.disabled)
            .padding(.trailing, -6)
    }

    private func label(_ text: String) -> some View {
        Text(text)
            .foregroundStyle(.secondary)
            .gridColumnAlignment(.trailing)
    }

    /// "Name <address>, …" with the addresses in the secondary color.
    private func addresses(_ list: [EmailAddress]) -> some View {
        var result = AttributedString()
        for (offset, address) in list.enumerated() {
            if offset > 0 { result += AttributedString(", ") }
            if let name = address.name, !name.isEmpty {
                result += AttributedString(name + " ")
                var detail = AttributedString("<\(address.address)>")
                detail.foregroundColor = .secondary
                result += detail
            } else {
                result += AttributedString(address.address)
            }
        }
        return Text(result)
            .fixedSize(horizontal: false, vertical: true)
    }
}
