import SwiftUI

/// Bold, italic, underline, lists and link for the body, shown under the header fields
/// when the toolbar's Aa button is on.
struct FormatBar: View {
    let controller: RichTextController

    var body: some View {
        let state = controller.state
        HStack(spacing: 2) {
            button("Bold", symbol: "bold", shortcut: "⌘B", isOn: state.bold) { controller.toggleBold() }
            button("Italic", symbol: "italic", shortcut: "⌘I", isOn: state.italic) { controller.toggleItalic() }
            button("Underline", symbol: "underline", shortcut: "⌘U", isOn: state.underline) { controller.toggleUnderline() }
            separator
            button("Bulleted List", symbol: "list.bullet", isOn: state.list == .bulleted) { controller.toggleList(.bulleted) }
            button("Numbered List", symbol: "list.number", isOn: state.list == .numbered) { controller.toggleList(.numbered) }
            separator
            button(state.hasLink ? "Edit Link" : "Add Link", symbol: "link", shortcut: "⌘K", isOn: state.hasLink) {
                controller.editLink()
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
    }

    private var separator: some View {
        Divider()
            .frame(height: 14)
            .padding(.horizontal, 6)
    }

    private func button(
        _ title: String, symbol: String, shortcut: String? = nil, isOn: Bool, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .medium))
                .frame(width: 28, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .foregroundStyle(isOn ? .primary : .secondary)
        .background {
            if isOn {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(Color.primary.opacity(0.09))
            }
        }
        .help(shortcut.map { "\(title) (\($0))" } ?? title)
        .accessibilityLabel(title)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

/// Asks for a link's address. Opened by ⌘K or the format bar's link button.
struct LinkSheet: View {
    let request: RichTextController.LinkRequest
    let controller: RichTextController

    @Environment(\.dismiss) private var dismiss
    @State private var address: String

    init(request: RichTextController.LinkRequest, controller: RichTextController) {
        self.request = request
        self.controller = controller
        _address = State(initialValue: request.url)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(request.hasLink ? "Edit Link" : "Add Link")
                .font(.headline)
            TextField("Link Address", text: $address, prompt: Text("example.com"))
                .textFieldStyle(.roundedBorder)
                .labelsHidden()
                .autocorrectionDisabled()
                .frame(width: 320)
                .onSubmit(apply)
            HStack {
                if request.hasLink {
                    Button("Remove Link") {
                        controller.removeLink(request)
                        dismiss()
                    }
                }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("OK", action: apply)
                    .keyboardShortcut(.defaultAction)
                    .disabled(RichTextController.url(from: address) == nil)
            }
        }
        .padding(20)
    }

    private func apply() {
        guard RichTextController.url(from: address) != nil else { return }
        controller.applyLink(address, to: request)
        dismiss()
    }
}
