import AppKit
import MacalKit
import SwiftUI

/// The palette over the main window: the panel, centered near the top, on a transparent
/// layer that closes it when clicked. Shown while `CommandPalette.isPresented`.
struct CommandPaletteOverlay: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ZStack(alignment: .top) {
            if model.palette.isPresented {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture { model.palette.dismiss() }
                    .accessibilityHidden(true)
                CommandPaletteView(palette: model.palette)
                    .padding(.top, 72)
                    .padding(.horizontal, 24)
                    .transition(.opacity.combined(with: .scale(scale: 0.98, anchor: .top)))
            }
        }
        .animation(.snappy(duration: 0.15), value: model.palette.isPresented)
    }
}

/// One field and the ranked items below it. ↑↓ move, Return runs, Esc closes.
private struct CommandPaletteView: View {
    let palette: CommandPalette

    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    @State private var query = ""
    @State private var highlighted = 0
    @State private var results: [PaletteItem] = []

    static let width: CGFloat = 600
    static let rowHeight: CGFloat = 30
    static let visibleRows = 9

    var body: some View {
        let rows = self.rows
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 17))
                    .foregroundStyle(.secondary)
                PaletteSearchField(
                    text: $query,
                    placeholder: "Search Commands, Mailboxes and Dates",
                    onMove: { move($0, count: rows.count) },
                    onSubmit: { submit(rows) },
                    onCancel: { palette.dismiss() }
                )
            }
            .padding(.horizontal, 14)
            .frame(height: 50)

            if !rows.isEmpty {
                Divider()
                list(rows)
            }
        }
        .frame(width: Self.width)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.1), lineWidth: 1)
        }
        .shadow(color: .black.opacity(0.18), radius: 24, y: 10)
        .onChange(of: query) { highlighted = 0 }
        .task(id: query) {
            let found = await palette.results(for: query, in: context)
            if !Task.isCancelled { results = found }
        }
    }

    private var context: PaletteContext {
        PaletteContext(
            model: model,
            mail: palette.mail,
            compose: { [openWindow, model] in openWindow.compose($0, model: model) },
            openSettings: { [openSettings] in openSettings() }
        )
    }

    /// Query results without a heading (a date) first, then the ranked fixed items, then
    /// the results under headings (messages).
    private var rows: [PaletteItem] {
        let leading = results.filter { $0.section == nil }
        let grouped = results.filter { $0.section != nil }
        return leading + palette.rankedItems(for: query, in: context) + grouped
    }

    private func list(_ rows: [PaletteItem]) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(rows.enumerated()), id: \.element.id) { index, item in
                        if let section = item.section, index == 0 || rows[index - 1].section != section {
                            Text(section)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 10)
                                .padding(.top, 8)
                                .padding(.bottom, 2)
                        }
                        PaletteRow(item: item, isHighlighted: index == highlighted)
                            .id(item.id)
                            .onTapGesture { palette.run(item) }
                            .onHover { if $0 { highlighted = index } }
                    }
                }
                .padding(6)
            }
            .frame(maxHeight: Self.rowHeight * CGFloat(Self.visibleRows) + 12)
            .fixedSize(horizontal: false, vertical: rows.count <= Self.visibleRows)
            .scrollIndicators(.automatic)
            .onChange(of: highlighted) {
                guard rows.indices.contains(highlighted) else { return }
                proxy.scrollTo(rows[highlighted].id)
            }
        }
    }

    private func move(_ delta: Int, count: Int) {
        guard count > 0 else { return }
        highlighted = min(max(highlighted + delta, 0), count - 1)
    }

    private func submit(_ rows: [PaletteItem]) {
        guard rows.indices.contains(highlighted) else { return }
        palette.run(rows[highlighted])
    }
}

private struct PaletteRow: View {
    let item: PaletteItem
    let isHighlighted: Bool

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: item.symbol)
                .frame(width: 20)
                .foregroundStyle(isHighlighted ? AnyShapeStyle(.white) : AnyShapeStyle(.secondary))
            Text(item.title)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 12)
            if let shortcut = item.shortcut {
                Text(shortcut)
                    .foregroundStyle(isHighlighted ? AnyShapeStyle(.white.opacity(0.85)) : AnyShapeStyle(.secondary))
            }
        }
        .foregroundStyle(isHighlighted ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
        .padding(.horizontal, 10)
        .frame(height: CommandPaletteView.rowHeight)
        .background {
            if isHighlighted {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Color.accentColor)
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }
}

/// A borderless text field that reports ↑, ↓, Return and Esc instead of handling them,
/// and takes the focus when it appears.
private struct PaletteSearchField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let onMove: (Int) -> Void
    let onSubmit: () -> Void
    let onCancel: () -> Void

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 20)
        field.placeholderString = placeholder
        field.cell?.usesSingleLineMode = true
        field.cell?.lineBreakMode = .byTruncatingTail
        field.delegate = context.coordinator
        let coordinator = context.coordinator
        DispatchQueue.main.async {
            guard let window = field.window else { return }
            coordinator.window = window
            coordinator.previousResponder = window.firstResponder
            window.makeFirstResponder(field)
        }
        return field
    }

    /// Gives the focus back to what had it before the palette opened (the message list).
    static func dismantleNSView(_ field: NSTextField, coordinator: Coordinator) {
        guard let window = coordinator.window, let previous = coordinator.previousResponder,
              previous !== field, (previous as? NSView)?.window === window
        else { return }
        window.makeFirstResponder(previous)
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text { field.stringValue = text }
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: PaletteSearchField
        weak var previousResponder: NSResponder?
        weak var window: NSWindow?

        init(parent: PaletteSearchField) {
            self.parent = parent
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            parent.text = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.moveUp(_:)): parent.onMove(-1)
            case #selector(NSResponder.moveDown(_:)): parent.onMove(1)
            case #selector(NSResponder.insertNewline(_:)): parent.onSubmit()
            case #selector(NSResponder.cancelOperation(_:)): parent.onCancel()
            default: return false
            }
            return true
        }
    }
}
