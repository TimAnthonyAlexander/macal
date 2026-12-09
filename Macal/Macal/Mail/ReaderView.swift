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

    private enum LoadState {
        case loading
        case loaded(MessageContent)
        case failed(String)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            MessageHeaderView(message: message, controller: controller)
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
                    resolveInlineImage: inlineImageResolver(content)
                )
            } else if let text = content.plainText, !text.isEmpty {
                PlainTextMessageView(text: text, pageScroll: pageScroll)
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
