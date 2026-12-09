import AppKit
import MacalKit
import SwiftUI

/// A To, Cc or Bcc field: recipients as tokens, followed by a text field for typing more.
///
/// Typed addresses become tokens on comma, semicolon, Return, Tab or when the field loses
/// focus. Backspace at the start of the text selects the last token, a second Backspace
/// removes it. While typing, suggestions from Contacts and cached mail appear below the
/// field; arrow keys move through them, Return or Tab picks one.
struct RecipientField: View {
    @Binding var recipients: [Recipient]
    @Binding var text: String
    /// Changes when the window wants this field focused.
    let focusRequest: Int
    let accessibilityLabel: String

    @Environment(AppModel.self) private var model
    @State private var selectedToken: UUID?
    @State private var hoveredToken: UUID?
    @State private var localFocus = 0

    var body: some View {
        RecipientFlowLayout {
            ForEach(recipients) { recipient in
                token(recipient)
            }
            RecipientInput(
                text: $text,
                focusRequest: focusRequest &+ localFocus,
                accessibilityLabel: accessibilityLabel,
                suggest: suggestions,
                onTextChange: { selectedToken = nil },
                onCommit: commit,
                onPick: pick,
                onDeleteBackward: deleteBackward,
                onDeleteForward: deleteSelected
            )
        }
    }

    // MARK: Tokens

    private func token(_ recipient: Recipient) -> some View {
        let isSelected = selectedToken == recipient.id
        let isHovered = hoveredToken == recipient.id
        let tint: Color = recipient.isValid ? .accentColor : .red.opacity(0.75)
        return HStack(spacing: 3) {
            Text(recipient.displayName)
                .lineLimit(1)
                .truncationMode(.middle)
            if isHovered {
                Button {
                    remove(recipient.id)
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 10))
                }
                .buttonStyle(.plain)
                .foregroundStyle(isSelected ? AnyShapeStyle(.white.opacity(0.8)) : AnyShapeStyle(.tertiary))
                .accessibilityLabel("Remove \(recipient.displayName)")
            }
        }
        .foregroundStyle(isSelected ? AnyShapeStyle(.white) : AnyShapeStyle(tint))
        .padding(.horizontal, 6)
        .padding(.vertical, 1)
        .background {
            Capsule(style: .continuous)
                .fill(isSelected ? tint : tint.opacity(isHovered ? 0.16 : 0.1))
        }
        .contentShape(Capsule(style: .continuous))
        .onHover { hoveredToken = $0 ? recipient.id : (hoveredToken == recipient.id ? nil : hoveredToken) }
        .onTapGesture(count: 2) { edit(recipient) }
        .onTapGesture {
            selectedToken = recipient.id
            localFocus &+= 1
        }
        .help(recipient.isValid ? recipient.fullText : "“\(recipient.address.address)” is not a valid address")
        .contextMenu {
            Button("Copy Address") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(recipient.fullText, forType: .string)
            }
            Button("Edit Address") { edit(recipient) }
            Divider()
            Button("Remove") { remove(recipient.id) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(recipient.isValid ? recipient.fullText : "Invalid address \(recipient.address.address)")
    }

    // MARK: Editing

    private func commit(_ typed: String) {
        let added = Recipient.parse(typed)
        guard !added.isEmpty else { return }
        recipients.append(contentsOf: added)
    }

    private func pick(_ address: EmailAddress) {
        recipients.append(Recipient(address: address))
    }

    private func remove(_ id: UUID) {
        recipients.removeAll { $0.id == id }
        if selectedToken == id { selectedToken = nil }
        if hoveredToken == id { hoveredToken = nil }
    }

    /// Double-click: the token goes back into the text field for editing.
    private func edit(_ recipient: Recipient) {
        if !text.trimmingCharacters(in: .whitespaces).isEmpty { commit(text) }
        remove(recipient.id)
        text = recipient.fullText
        localFocus &+= 1
    }

    /// Backspace at the start of the text: select the last token, then remove it.
    private func deleteBackward() -> Bool {
        if deleteSelected() { return true }
        guard let last = recipients.last else { return false }
        selectedToken = last.id
        return true
    }

    private func deleteSelected() -> Bool {
        guard let id = selectedToken else { return false }
        remove(id)
        return true
    }

    private func suggestions(_ query: String) async -> [EmailAddress] {
        let existing = Set(recipients.map { $0.address.address.lowercased() })
        return await AddressSuggester.shared.suggestions(for: query, library: model.library, excluding: existing)
    }
}

/// Tokens left to right, wrapping; the last subview (the text field) takes the rest of the
/// line, or a new line when less than `minInputWidth` is left.
struct RecipientFlowLayout: Layout {
    var spacing: CGFloat = 4
    var lineSpacing: CGFloat = 4
    var minInputWidth: CGFloat = 120

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) -> CGSize {
        let width = Self.width(proposal)
        let frames = arrange(width: width, subviews: subviews)
        return CGSize(width: width, height: frames.map(\.maxY).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) {
        let frames = arrange(width: bounds.width, subviews: subviews)
        for (subview, frame) in zip(subviews, frames) {
            subview.place(
                at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                proposal: ProposedViewSize(frame.size))
        }
    }

    func explicitAlignment(
        of guide: VerticalAlignment, in bounds: CGRect, proposal: ProposedViewSize,
        subviews: Subviews, cache: inout Void
    ) -> CGFloat? {
        guard guide == .firstTextBaseline, let first = subviews.first else { return nil }
        let frames = arrange(width: bounds.width, subviews: subviews)
        guard let frame = frames.first else { return nil }
        return frame.minY + first.dimensions(in: ProposedViewSize(frame.size))[.firstTextBaseline]
    }

    private static func width(_ proposal: ProposedViewSize) -> CGFloat {
        guard let width = proposal.width, width.isFinite else { return 400 }
        return width
    }

    /// Frames line by line, each item centered vertically in its line.
    private func arrange(width: CGFloat, subviews: Subviews) -> [CGRect] {
        var lines: [[(index: Int, size: CGSize)]] = [[]]
        var x: CGFloat = 0
        for (index, subview) in subviews.enumerated() {
            let isInput = index == subviews.count - 1
            var size = subview.sizeThatFits(.unspecified)
            if isInput {
                if width - x < minInputWidth, x > 0 {
                    lines.append([])
                    x = 0
                }
                size.width = max(width - x, 1)
                size.height = subview.sizeThatFits(ProposedViewSize(width: size.width, height: nil)).height
            } else {
                size.width = min(size.width, width)
                if x + size.width > width, x > 0 {
                    lines.append([])
                    x = 0
                }
            }
            lines[lines.count - 1].append((index, size))
            x += size.width + spacing
        }

        var frames = Array(repeating: CGRect.zero, count: subviews.count)
        var y: CGFloat = 0
        for line in lines where !line.isEmpty {
            let height = line.map(\.size.height).max() ?? 0
            var lineX: CGFloat = 0
            for item in line {
                frames[item.index] = CGRect(
                    x: lineX, y: y + (height - item.size.height) / 2,
                    width: item.size.width, height: item.size.height)
                lineX += item.size.width + spacing
            }
            y += height + lineSpacing
        }
        return frames
    }
}

// MARK: - Text input

/// The text field after the tokens. AppKit so it gets every editing command (arrows,
/// Return, Tab, Backspace at the start) before the field editor acts on it.
struct RecipientInput: NSViewRepresentable {
    @Binding var text: String
    let focusRequest: Int
    let accessibilityLabel: String
    let suggest: (String) async -> [EmailAddress]
    let onTextChange: () -> Void
    let onCommit: (String) -> Void
    let onPick: (EmailAddress) -> Void
    let onDeleteBackward: () -> Bool
    let onDeleteForward: () -> Bool

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField(string: text)
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: NSFont.systemFontSize)
        field.lineBreakMode = .byTruncatingTail
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.delegate = context.coordinator
        field.setAccessibilityLabel(accessibilityLabel)
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        context.coordinator.field = field
        context.coordinator.appliedFocusRequest = focusRequest
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        if field.stringValue != text, field.currentEditor() == nil || coordinator.isExternalChange(text) {
            field.stringValue = text
            if let editor = field.currentEditor() {
                editor.selectedRange = NSRange(location: (text as NSString).length, length: 0)
            }
        }
        if coordinator.appliedFocusRequest != focusRequest {
            coordinator.appliedFocusRequest = focusRequest
            DispatchQueue.main.async {
                guard let window = field.window else { return }
                if field.currentEditor() == nil { window.makeFirstResponder(field) }
                field.currentEditor()?.selectedRange = NSRange(location: (field.stringValue as NSString).length, length: 0)
            }
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSTextField, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 120, height: ceil(nsView.intrinsicContentSize.height))
    }

    static func dismantleNSView(_ field: NSTextField, coordinator: Coordinator) {
        coordinator.suggestions.hide()
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: RecipientInput?
        weak var field: NSTextField?
        var appliedFocusRequest = 0
        let suggestions = SuggestionPanel()
        private var queryTask: Task<Void, Never>?
        /// The text this coordinator last reported, to tell outside changes apart.
        private var reportedText = ""
        private var resignObserver: NSObjectProtocol?

        override init() {
            super.init()
            suggestions.onPick = { [weak self] address in self?.pick(address) }
        }

        func isExternalChange(_ text: String) -> Bool { text != reportedText }

        private func report(_ text: String) {
            reportedText = text
            parent?.text = text
        }

        // MARK: Typing

        func controlTextDidBeginEditing(_ obj: Notification) {
            guard resignObserver == nil, let window = field?.window else { return }
            resignObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didResignKeyNotification, object: window, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.suggestions.hide() }
            }
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field else { return }
            AddressSuggester.shared.userStartedTyping()
            parent?.onTextChange()
            var value = field.stringValue
            // A separator outside quotes and angle brackets turns everything before it into tokens.
            if let split = Self.lastSeparator(in: value) {
                let committed = String(value[..<split])
                value = String(value[value.index(after: split)...]).trimmingCharacters(in: .whitespaces)
                if !committed.trimmingCharacters(in: .whitespaces).isEmpty { parent?.onCommit(committed) }
                field.stringValue = value
            }
            report(value)
            scheduleQuery(value)
        }

        func controlTextDidEndEditing(_ obj: Notification) {
            commitTypedText()
            suggestions.hide()
            if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
            resignObserver = nil
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.insertNewline(_:)):
                if let picked = suggestions.highlightedItem {
                    pick(picked)
                } else {
                    commitTypedText()
                }
                return true
            case #selector(NSResponder.insertTab(_:)), #selector(NSResponder.insertBacktab(_:)):
                if selector == #selector(NSResponder.insertTab(_:)), let picked = suggestions.highlightedItem {
                    pick(picked)
                    return true
                }
                commitTypedText()
                return false
            case #selector(NSResponder.moveDown(_:)):
                guard suggestions.isVisible else { return false }
                suggestions.moveHighlight(by: 1)
                return true
            case #selector(NSResponder.moveUp(_:)):
                guard suggestions.isVisible else { return false }
                suggestions.moveHighlight(by: -1)
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                guard suggestions.isVisible else { return false }
                suggestions.hide()
                return true
            case #selector(NSResponder.deleteBackward(_:)):
                let range = textView.selectedRange()
                guard range.location == 0, range.length == 0 else { return false }
                return parent?.onDeleteBackward() ?? false
            case #selector(NSResponder.deleteForward(_:)):
                guard textView.string.isEmpty else { return false }
                return parent?.onDeleteForward() ?? false
            default:
                return false
            }
        }

        // MARK: Committing

        private func commitTypedText() {
            guard let field else { return }
            let typed = field.stringValue.trimmingCharacters(in: .whitespaces)
            guard !typed.isEmpty else { return }
            parent?.onCommit(typed)
            field.stringValue = ""
            report("")
            queryTask?.cancel()
            suggestions.hide()
        }

        private func pick(_ address: EmailAddress) {
            parent?.onPick(address)
            field?.stringValue = ""
            report("")
            queryTask?.cancel()
            suggestions.hide()
        }

        // MARK: Suggestions

        private func scheduleQuery(_ value: String) {
            queryTask?.cancel()
            let query = value.trimmingCharacters(in: .whitespaces)
            guard !query.isEmpty, let suggest = parent?.suggest else {
                suggestions.hide()
                return
            }
            queryTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(60))
                guard !Task.isCancelled else { return }
                let results = await suggest(query)
                guard !Task.isCancelled, let self, let field,
                      field.stringValue.trimmingCharacters(in: .whitespaces) == query,
                      field.currentEditor() != nil
                else { return }
                if results.isEmpty {
                    suggestions.hide()
                    return
                }
                // A complete address that isn't one of the suggestions stays what Return commits.
                let typedIsAddress = ComposeModel.isValid(query)
                    && !results.contains { $0.address.caseInsensitiveCompare(query) == .orderedSame }
                suggestions.show(results, highlighted: typedIsAddress ? nil : 0, below: field)
            }
        }

        /// The index of the last "," or ";" outside quotes and angle brackets.
        static func lastSeparator(in text: String) -> String.Index? {
            var inQuotes = false
            var depth = 0
            var result: String.Index?
            var index = text.startIndex
            while index < text.endIndex {
                let character = text[index]
                switch character {
                case "\"": inQuotes.toggle()
                case "<" where !inQuotes: depth += 1
                case ">" where !inQuotes: depth = max(0, depth - 1)
                case ",", ";": if !inQuotes, depth == 0 { result = index }
                default: break
                }
                index = text.index(after: index)
            }
            return result
        }
    }
}

// MARK: - Suggestion panel

/// The suggestion list: a borderless child window below the field, like AppKit's own
/// completion windows. It never becomes key, so typing stays in the field.
@MainActor
final class SuggestionPanel {
    var onPick: ((EmailAddress) -> Void)?
    private(set) var items: [EmailAddress] = []
    private var highlighted: Int?
    private var panel: NSPanel?
    private var hosting: FirstMouseHostingView<SuggestionList>?

    var isVisible: Bool { panel?.isVisible == true }

    var highlightedItem: EmailAddress? {
        guard isVisible, let highlighted, items.indices.contains(highlighted) else { return nil }
        return items[highlighted]
    }

    static let rowHeight: CGFloat = 24
    static let width: CGFloat = 380

    func show(_ items: [EmailAddress], highlighted: Int?, below field: NSView) {
        guard let window = field.window else { return }
        self.items = items
        self.highlighted = highlighted
        let panel = panel ?? makePanel()
        refresh()
        let height = CGFloat(items.count) * Self.rowHeight + 10
        let fieldRect = window.convertToScreen(field.convert(field.bounds, to: nil))
        let frame = NSRect(x: fieldRect.minX - 10, y: fieldRect.minY - 6 - height, width: Self.width, height: height)
        panel.setFrame(frame, display: true)
        if panel.parent == nil {
            window.addChildWindow(panel, ordered: .above)
        }
        panel.orderFront(nil)
        panel.invalidateShadow()
    }

    func hide() {
        guard let panel else { return }
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
        items = []
        highlighted = nil
    }

    func moveHighlight(by delta: Int) {
        guard !items.isEmpty else { return }
        let next = (highlighted ?? (delta > 0 ? -1 : items.count)) + delta
        highlighted = min(max(next, 0), items.count - 1)
        refresh()
    }

    private func refresh() {
        hosting?.rootView = SuggestionList(
            items: items, highlighted: highlighted,
            onHover: { [weak self] index in
                guard let self, highlighted != index else { return }
                highlighted = index
                refresh()
            },
            onPick: { [weak self] address in self?.onPick?(address) }
        )
    }

    private func makePanel() -> NSPanel {
        let panel = NonKeyPanel(
            contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 100),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = true
        panel.isReleasedWhenClosed = false

        let background = NSVisualEffectView()
        background.material = .menu
        background.blendingMode = .behindWindow
        background.state = .active
        background.wantsLayer = true
        background.layer?.cornerRadius = 9
        background.layer?.cornerCurve = .continuous
        background.layer?.masksToBounds = true
        background.layer?.borderWidth = 0.5
        background.layer?.borderColor = NSColor.separatorColor.cgColor

        let hosting = FirstMouseHostingView(rootView: SuggestionList(items: [], highlighted: nil, onHover: { _ in }, onPick: { _ in }))
        hosting.translatesAutoresizingMaskIntoConstraints = false
        background.addSubview(hosting)
        NSLayoutConstraint.activate([
            hosting.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            hosting.trailingAnchor.constraint(equalTo: background.trailingAnchor),
            hosting.topAnchor.constraint(equalTo: background.topAnchor),
            hosting.bottomAnchor.constraint(equalTo: background.bottomAnchor),
        ])
        panel.contentView = background
        self.panel = panel
        self.hosting = hosting
        return panel
    }
}

private final class NonKeyPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Lets the first click on a suggestion pick it, even though its window is never key.
final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

struct SuggestionList: View {
    let items: [EmailAddress]
    let highlighted: Int?
    let onHover: (Int) -> Void
    let onPick: (EmailAddress) -> Void

    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.offset) { index, address in
                let isHighlighted = index == highlighted
                HStack(spacing: 8) {
                    if let name = address.name?.trimmingCharacters(in: .whitespaces), !name.isEmpty {
                        Text(name)
                            .lineLimit(1)
                            .layoutPriority(1)
                        Text(address.address)
                            .foregroundStyle(isHighlighted ? AnyShapeStyle(.white.opacity(0.8)) : AnyShapeStyle(.secondary))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    } else {
                        Text(address.address)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer(minLength: 0)
                }
                .foregroundStyle(isHighlighted ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
                .padding(.horizontal, 9)
                .frame(height: SuggestionPanel.rowHeight)
                .background {
                    if isHighlighted {
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(Color.accentColor)
                    }
                }
                .contentShape(Rectangle())
                .onHover { if $0 { onHover(index) } }
                .onTapGesture { onPick(address) }
            }
        }
        .padding(5)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}
