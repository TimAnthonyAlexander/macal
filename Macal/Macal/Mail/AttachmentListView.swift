import AppKit
import MacalKit
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

/// The message's attachments: click one to Quick Look it, or save it with the button.
struct AttachmentListView: View {
    let message: MessageSummary
    let attachments: [IndexedAttachment]

    @Environment(AppModel.self) private var model
    @State private var previewURL: URL?
    @State private var busyIndex: Int?
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(attachments) { attachment in
                row(attachment)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .quickLookPreview($previewURL)
        .alert("Couldn’t Open Attachment", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("OK") {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private func row(_ attachment: IndexedAttachment) -> some View {
        let name = displayName(attachment.info)
        return HStack(spacing: 8) {
            Button {
                preview(attachment)
            } label: {
                HStack(spacing: 8) {
                    Image(nsImage: icon(for: attachment.info))
                        .resizable()
                        .frame(width: 20, height: 20)
                    Text(name)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(attachment.info.size.formatted(.byteCount(style: .file)))
                        .foregroundStyle(.secondary)
                        .fixedSize()
                    if busyIndex == attachment.index {
                        ProgressView().controlSize(.mini)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Quick Look")
            .accessibilityLabel("Quick Look \(name)")

            Button {
                save(attachment)
            } label: {
                Image(systemName: "arrow.down.circle")
            }
            .buttonStyle(.borderless)
            .help("Save Attachment…")
            .accessibilityLabel("Save \(name)")
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
    }

    private func displayName(_ info: AttachmentInfo) -> String {
        if let filename = info.filename, !filename.isEmpty { return filename }
        let ext = UTType(mimeType: info.mimeType)?.preferredFilenameExtension
        return ext.map { "Attachment.\($0)" } ?? "Attachment"
    }

    private func icon(for info: AttachmentInfo) -> NSImage {
        if let filename = info.filename, let type = UTType(filenameExtension: (filename as NSString).pathExtension) {
            return NSWorkspace.shared.icon(for: type)
        }
        return NSWorkspace.shared.icon(for: UTType(mimeType: info.mimeType) ?? .data)
    }

    private func preview(_ attachment: IndexedAttachment) {
        guard busyIndex == nil else { return }
        busyIndex = attachment.index
        Task {
            defer { busyIndex = nil }
            do {
                let data = try await model.library.attachmentData(of: message, index: attachment.index)
                let directory = FileManager.default.temporaryDirectory
                    .appending(path: "MacalQuickLook/\(UUID().uuidString)", directoryHint: .isDirectory)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let url = directory.appending(path: safeFilename(displayName(attachment.info)))
                try data.write(to: url)
                previewURL = url
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func save(_ attachment: IndexedAttachment) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = safeFilename(displayName(attachment.info))
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        busyIndex = attachment.index
        Task {
            defer { busyIndex = nil }
            do {
                let data = try await model.library.attachmentData(of: message, index: attachment.index)
                try data.write(to: url, options: .atomic)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    /// Attachment names come from the sender; keep them to one path component.
    private func safeFilename(_ name: String) -> String {
        let cleaned = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        return cleaned.hasPrefix(".") ? "_" + cleaned : cleaned
    }
}
