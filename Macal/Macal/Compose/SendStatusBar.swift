import MacalKit
import SwiftUI

/// Bottom of the main window's content panel: "Sending “Subject”… Undo" while a message
/// waits out the Undo Send delay, and a failed send with "Show Message".
struct SendStatusBar: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let queue = model.sending
        VStack(spacing: 0) {
            if let failure = queue.failure {
                BannerCard {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle")
                            .foregroundStyle(.secondary)
                        Text("“\(Self.subject(failure.subject))” couldn’t be sent. \(failure.message)")
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 4)
                        Button("Show Message") {
                            queue.failure = nil
                            openWindow.compose(.restored(failure.compose), model: model)
                        }
                        .controlSize(.small)
                        .fixedSize()
                        Button {
                            queue.failure = nil
                        } label: {
                            Image(systemName: "xmark")
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                        .help("Dismiss")
                        .accessibilityLabel("Dismiss")
                    }
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .id(failure.id)
            }
            if let item = queue.pending.last {
                BannerCard {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text(queue.pending.count == 1
                             ? "Sending “\(Self.subject(item.subject))”…"
                             : "Sending \(queue.pending.count) messages…")
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Button("Undo") {
                            if let compose = queue.undo(item.id) {
                                openWindow.compose(.restored(compose), model: model)
                            }
                        }
                        .buttonStyle(.link)
                        .fixedSize()
                        .help("Undo Send")
                    }
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.snappy(duration: 0.25), value: queue.pending.map(\.id))
        .animation(.snappy(duration: 0.25), value: queue.failure?.id)
    }

    private static func subject(_ subject: String) -> String {
        let trimmed = subject.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? "No Subject" : trimmed
    }
}
