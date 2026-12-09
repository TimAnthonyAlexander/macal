import AppKit
import MacalKit
import Observation
import SwiftUI

/// Formatting commands and the formatting at the insertion point, shared by the editor,
/// the format bar and the window's menus. One per compose window.
@MainActor
@Observable
final class RichTextController {
    enum ListStyle: Equatable {
        case bulleted, numbered
    }

    struct State: Equatable {
        var bold = false
        var italic = false
        var underline = false
        var list: ListStyle?
        var hasLink = false
    }

    /// What the link sheet edits: the text range and the link it has now.
    struct LinkRequest: Identifiable {
        let id = UUID()
        let range: NSRange
        let url: String
        let hasLink: Bool
    }

    private(set) var state = State()
    var linkRequest: LinkRequest?

    @ObservationIgnored weak var textView: ComposeTextView?

    static var baseFont: NSFont { .systemFont(ofSize: NSFont.systemFontSize) }

    static var baseAttributes: [NSAttributedString.Key: Any] {
        [.font: baseFont, .foregroundColor: NSColor.textColor]
    }

    static func attributed(_ plain: String) -> NSAttributedString {
        NSAttributedString(string: plain, attributes: baseAttributes)
    }

    // MARK: Focus

    /// Puts the insertion point at the start of the text and focuses the editor.
    func focusAtStart() {
        guard let textView, let window = textView.window else { return }
        window.makeFirstResponder(textView)
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        textView.scrollRangeToVisible(NSRange(location: 0, length: 0))
    }

    // MARK: Inline formatting

    func toggleBold() { toggle(trait: .boldFontMask, symbolic: .bold) }
    func toggleItalic() { toggle(trait: .italicFontMask, symbolic: .italic) }

    private func toggle(trait: NSFontTraitMask, symbolic: NSFontDescriptor.SymbolicTraits) {
        guard let textView, textView.isEditable, let storage = textView.textStorage else { return }
        let manager = NSFontManager.shared
        let range = textView.selectedRange()
        func has(_ font: NSFont) -> Bool { font.fontDescriptor.symbolicTraits.contains(symbolic) }
        func convert(_ font: NSFont, add: Bool) -> NSFont {
            add ? manager.convert(font, toHaveTrait: trait) : manager.convert(font, toNotHaveTrait: trait)
        }

        if range.length == 0 {
            var attributes = textView.typingAttributes
            let font = attributes[.font] as? NSFont ?? Self.baseFont
            attributes[.font] = convert(font, add: !has(font))
            textView.typingAttributes = attributes
            updateState()
            return
        }
        var allHave = true
        storage.enumerateAttribute(.font, in: range) { value, _, stop in
            if !has(value as? NSFont ?? Self.baseFont) {
                allHave = false
                stop.pointee = true
            }
        }
        guard textView.shouldChangeText(in: range, replacementString: nil) else { return }
        storage.beginEditing()
        storage.enumerateAttribute(.font, in: range) { value, subrange, _ in
            storage.addAttribute(.font, value: convert(value as? NSFont ?? Self.baseFont, add: !allHave), range: subrange)
        }
        storage.endEditing()
        textView.didChangeText()
        updateState()
    }

    func toggleUnderline() {
        guard let textView, textView.isEditable, let storage = textView.textStorage else { return }
        let range = textView.selectedRange()
        func isUnderlined(_ value: Any?) -> Bool { (value as? Int ?? 0) != 0 }

        if range.length == 0 {
            var attributes = textView.typingAttributes
            attributes[.underlineStyle] = isUnderlined(attributes[.underlineStyle]) ? nil : NSUnderlineStyle.single.rawValue
            textView.typingAttributes = attributes
            updateState()
            return
        }
        var allHave = true
        storage.enumerateAttribute(.underlineStyle, in: range) { value, _, stop in
            if !isUnderlined(value) {
                allHave = false
                stop.pointee = true
            }
        }
        guard textView.shouldChangeText(in: range, replacementString: nil) else { return }
        storage.beginEditing()
        if allHave {
            storage.removeAttribute(.underlineStyle, range: range)
        } else {
            storage.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: range)
        }
        storage.endEditing()
        textView.didChangeText()
        updateState()
    }

    // MARK: Lists

    /// Turns the selected paragraphs into a list of this style, or back into plain
    /// paragraphs when they already are one. AppKit keeps a list's markers in the text as
    /// "\t•\t", and continues or ends the list on Return by itself.
    func toggleList(_ style: ListStyle) {
        guard let textView, textView.isEditable, let storage = textView.textStorage else { return }
        let string = storage.string as NSString
        let selection = textView.selectedRange()
        let range = string.paragraphRange(for: selection)
        let paragraphs = Self.paragraphRanges(in: range, of: string)

        let removing = paragraphs.allSatisfy { Self.listStyle(at: $0.location, in: storage) == style }
        let list = NSTextList(markerFormat: style == .bulleted ? .disc : NSTextList.MarkerFormat("{decimal}."), options: 0)

        let result = NSMutableAttributedString()
        // How far the first paragraph's text moved, to keep the insertion point in place.
        var markerDelta = 0
        for (index, paragraph) in paragraphs.enumerated() {
            let original = paragraph.length > 0
                ? storage.attributedSubstring(from: paragraph)
                : NSAttributedString(string: "", attributes: textView.typingAttributes)
            let line = NSMutableAttributedString(attributedString: original)
            let existingMarker = Self.markerLength(of: line)
            if existingMarker > 0 {
                line.deleteCharacters(in: NSRange(location: 0, length: existingMarker))
            }
            var attributes = line.length > 0 ? line.attributes(at: 0, effectiveRange: nil) : textView.typingAttributes
            attributes[.link] = nil
            let paragraphStyle = removing ? NSParagraphStyle.default : Self.paragraphStyle(for: list)
            var newMarker = 0
            if !removing {
                let marker = "\t\(list.marker(forItemNumber: index + 1))\t"
                newMarker = (marker as NSString).length
                line.insert(NSAttributedString(string: marker, attributes: attributes), at: 0)
            }
            line.addAttribute(.paragraphStyle, value: paragraphStyle, range: NSRange(location: 0, length: line.length))
            if index == 0 { markerDelta = newMarker - existingMarker }
            result.append(line)
        }

        guard textView.shouldChangeText(in: range, replacementString: result.string) else { return }
        storage.replaceCharacters(in: range, with: result)
        textView.didChangeText()

        if selection.length == 0 {
            let location = max(range.location, min(selection.location + markerDelta, range.location + result.length))
            textView.setSelectedRange(NSRange(location: location, length: 0))
        } else {
            textView.setSelectedRange(NSRange(location: range.location, length: max(0, result.length - (result.string.hasSuffix("\n") ? 1 : 0))))
        }
        var typing = textView.typingAttributes
        typing[.paragraphStyle] = removing ? NSParagraphStyle.default : Self.paragraphStyle(for: list)
        textView.typingAttributes = typing
        updateState()
    }

    static func paragraphStyle(for list: NSTextList) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.textLists = [list]
        style.tabStops = [
            NSTextTab(textAlignment: .left, location: 10),
            NSTextTab(textAlignment: .left, location: 26),
        ]
        style.headIndent = 26
        style.firstLineHeadIndent = 0
        return style
    }

    /// Each paragraph in `range`, including its line break. An empty document is one empty paragraph.
    private static func paragraphRanges(in range: NSRange, of string: NSString) -> [NSRange] {
        guard range.length > 0 else { return [range] }
        var result: [NSRange] = []
        var location = range.location
        while location < NSMaxRange(range) {
            let paragraph = string.paragraphRange(for: NSRange(location: location, length: 0))
            result.append(paragraph)
            location = NSMaxRange(paragraph)
        }
        return result
    }

    private static func markerLength(of line: NSAttributedString) -> Int {
        guard line.length > 0,
              let style = line.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle,
              !style.textLists.isEmpty,
              let match = line.string.prefixMatch(of: /\t[^\t\n]*\t/)
        else { return 0 }
        return (String(match.output) as NSString).length
    }

    private static func listStyle(at location: Int, in text: NSAttributedString) -> ListStyle? {
        guard location < text.length,
              let style = text.attribute(.paragraphStyle, at: location, effectiveRange: nil) as? NSParagraphStyle,
              let list = style.textLists.last
        else { return nil }
        return list.isNumbered ? .numbered : .bulleted
    }

    // MARK: Links

    /// Asks for a link for the selection, or the link under the insertion point.
    func editLink() {
        guard let textView, textView.isEditable, let storage = textView.textStorage else { return }
        var range = textView.selectedRange()
        var existing: String?
        let probe = range.length > 0 ? range.location : max(0, range.location - 1)
        if probe < storage.length {
            var linkRange = NSRange()
            if let value = storage.attribute(.link, at: probe, longestEffectiveRange: &linkRange,
                                             in: NSRange(location: 0, length: storage.length)) {
                existing = (value as? URL)?.absoluteString ?? value as? String
                if range.length == 0 { range = linkRange }
            }
        }
        var suggestion = existing ?? ""
        if existing == nil, range.length > 0 {
            let selected = (storage.string as NSString).substring(with: range).trimmingCharacters(in: .whitespaces)
            if Self.url(from: selected) != nil, selected.contains(".") || selected.contains("@") { suggestion = selected }
        }
        linkRequest = LinkRequest(range: range, url: suggestion, hasLink: existing != nil)
    }

    func applyLink(_ text: String, to request: LinkRequest) {
        guard let textView, let storage = textView.textStorage, let url = Self.url(from: text) else { return }
        let range = NSIntersectionRange(request.range, NSRange(location: 0, length: storage.length))
        if range.length == 0 {
            // Nothing selected: insert the address itself as the link text.
            let shown = url.scheme == "mailto" ? String(url.absoluteString.dropFirst("mailto:".count)) : url.absoluteString
            var attributes = textView.typingAttributes
            attributes[.link] = url
            let inserted = NSAttributedString(string: shown, attributes: attributes)
            let at = NSRange(location: min(request.range.location, storage.length), length: 0)
            guard textView.shouldChangeText(in: at, replacementString: shown) else { return }
            storage.replaceCharacters(in: at, with: inserted)
            textView.didChangeText()
            textView.setSelectedRange(NSRange(location: at.location + inserted.length, length: 0))
            var typing = textView.typingAttributes
            typing[.link] = nil
            textView.typingAttributes = typing
        } else {
            guard textView.shouldChangeText(in: range, replacementString: nil) else { return }
            storage.addAttribute(.link, value: url, range: range)
            textView.didChangeText()
        }
        textView.window?.makeFirstResponder(textView)
        updateState()
    }

    func removeLink(_ request: LinkRequest) {
        guard let textView, let storage = textView.textStorage else { return }
        let range = NSIntersectionRange(request.range, NSRange(location: 0, length: storage.length))
        guard range.length > 0, textView.shouldChangeText(in: range, replacementString: nil) else { return }
        storage.removeAttribute(.link, range: range)
        textView.didChangeText()
        textView.window?.makeFirstResponder(textView)
        updateState()
    }

    /// "example.com" → https://example.com, "a@b.c" → mailto:a@b.c. Nil for anything else.
    static func url(from text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(" ") else { return nil }
        if let url = URL(string: trimmed), let scheme = url.scheme?.lowercased() {
            return ["http", "https", "mailto"].contains(scheme) ? url : nil
        }
        if ComposeModel.isValid(trimmed) { return URL(string: "mailto:\(trimmed)") }
        guard trimmed.contains(".") else { return nil }
        return URL(string: "https://\(trimmed)")
    }

    // MARK: Plain lines

    /// Inserts `lines` as plain paragraphs at the insertion point (replacing a selection), each
    /// on a line of its own, puts the insertion point after them and focuses the editor.
    func insertLines(_ lines: [String]) {
        guard !lines.isEmpty, let textView, textView.isEditable, let storage = textView.textStorage else { return }
        let string = storage.string as NSString
        let range = NSIntersectionRange(textView.selectedRange(), NSRange(location: 0, length: string.length))
        var text = lines.joined(separator: "\n")
        if range.location > 0, string.character(at: range.location - 1) != 0x0A { text = "\n" + text }
        let end = NSMaxRange(range)
        if end < string.length, string.character(at: end) != 0x0A { text += "\n" }
        guard textView.shouldChangeText(in: range, replacementString: text) else { return }
        storage.replaceCharacters(in: range, with: Self.attributed(text))
        textView.didChangeText()
        textView.setSelectedRange(NSRange(location: range.location + (text as NSString).length, length: 0))
        textView.typingAttributes = Self.baseAttributes
        textView.window?.makeFirstResponder(textView)
        updateState()
    }

    // MARK: State

    func updateState() {
        guard let textView, let storage = textView.textStorage else { return }
        let range = textView.selectedRange()
        var attributes = textView.typingAttributes
        if range.length > 0, range.location < storage.length {
            attributes = storage.attributes(at: range.location, effectiveRange: nil)
        }
        let font = attributes[.font] as? NSFont ?? Self.baseFont
        let traits = font.fontDescriptor.symbolicTraits
        var next = State()
        next.bold = traits.contains(.bold)
        next.italic = traits.contains(.italic)
        next.underline = (attributes[.underlineStyle] as? Int ?? 0) != 0
        let paragraphLocation = (storage.string as NSString).paragraphRange(for: NSRange(location: min(range.location, storage.length), length: 0)).location
        next.list = Self.listStyle(at: paragraphLocation, in: storage)
            ?? (attributes[.paragraphStyle] as? NSParagraphStyle)?.textLists.last.map { $0.isNumbered ? .numbered : .bulleted }
        let probe = range.length > 0 ? range.location : range.location - 1
        next.hasLink = probe >= 0 && probe < storage.length && storage.attribute(.link, at: probe, effectiveRange: nil) != nil
        if next != state { state = next }
    }
}

// MARK: - Text view

/// The body's text view: rich text, plain paste, formatting shortcuts, and file drops
/// handed to the window as attachments.
final class ComposeTextView: NSTextView {
    weak var controller: RichTextController?
    var onDropFiles: (([URL]) -> Void)?

    override func paste(_ sender: Any?) {
        pasteAsPlainText(sender)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self, isEditable,
              event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
              let key = event.charactersIgnoringModifiers?.lowercased()
        else { return super.performKeyEquivalent(with: event) }
        switch key {
        case "b": controller?.toggleBold()
        case "i": controller?.toggleItalic()
        case "u": controller?.toggleUnderline()
        case "k": controller?.editLink()
        default: return super.performKeyEquivalent(with: event)
        }
        return true
    }

    // Files dropped on the text become attachments instead of inline file references.

    private func fileURLs(_ info: any NSDraggingInfo) -> [URL] {
        let urls = info.draggingPasteboard.readObjects(
            forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        return urls ?? []
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        fileURLs(sender).isEmpty ? super.draggingEntered(sender) : .copy
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        fileURLs(sender).isEmpty ? super.draggingUpdated(sender) : .copy
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let urls = fileURLs(sender)
        guard !urls.isEmpty else { return super.performDragOperation(sender) }
        onDropFiles?(urls)
        return true
    }
}

// MARK: - Editor view

/// The message body: the rich text editor with the quoted original below it, both in one
/// scroll view so they scroll together like in Apple Mail.
struct RichTextEditor: NSViewRepresentable {
    let controller: RichTextController
    let text: NSAttributedString
    /// Changes whenever `text` was replaced from outside the editor (loading, signature swap).
    let revision: Int
    let quoted: QuotedOriginal?
    let isEditable: Bool
    let onChange: (NSAttributedString) -> Void
    let onRemoveQuote: () -> Void
    let onDropFiles: ([URL]) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let coordinator = context.coordinator
        let scrollView = NSScrollView()
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder

        let document = ComposeDocumentView(textView: coordinator.textView)
        scrollView.documentView = document
        scrollView.contentView.postsFrameChangedNotifications = true
        coordinator.document = document
        coordinator.observe(scrollView.contentView)

        let textView = coordinator.textView
        textView.delegate = coordinator
        textView.controller = controller
        controller.textView = textView
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        let textView = coordinator.textView
        textView.controller = controller
        textView.onDropFiles = onDropFiles
        controller.textView = textView
        textView.isEditable = isEditable
        if coordinator.appliedRevision != revision {
            coordinator.appliedRevision = revision
            let selection = textView.selectedRange()
            coordinator.isApplying = true
            textView.textStorage?.setAttributedString(text)
            coordinator.isApplying = false
            let location = min(selection.location, (textView.string as NSString).length)
            textView.setSelectedRange(NSRange(location: location, length: 0))
            textView.typingAttributes = RichTextController.baseAttributes
            textView.undoManager?.removeAllActions(withTarget: textView.textStorage as Any)
        }
        coordinator.document?.setQuote(quoted, onRemove: onRemoveQuote)
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: RichTextEditor?
        var appliedRevision = -1
        var isApplying = false
        weak var document: ComposeDocumentView?
        private var observers: [NSObjectProtocol] = []

        let textView: ComposeTextView = {
            let textView = ComposeTextView(usingTextLayoutManager: false)
            textView.isRichText = true
            textView.importsGraphics = false
            textView.allowsUndo = true
            textView.usesFontPanel = false
            textView.usesRuler = false
            textView.drawsBackground = false
            textView.isAutomaticQuoteSubstitutionEnabled = false
            textView.isAutomaticDashSubstitutionEnabled = false
            textView.isAutomaticLinkDetectionEnabled = false
            textView.isContinuousSpellCheckingEnabled = true
            textView.isVerticallyResizable = true
            textView.isHorizontallyResizable = false
            textView.textContainer?.widthTracksTextView = true
            textView.textContainerInset = NSSize(width: 11, height: 12)
            textView.typingAttributes = RichTextController.baseAttributes
            textView.linkTextAttributes = [
                .foregroundColor: NSColor.linkColor,
                .underlineStyle: NSUnderlineStyle.single.rawValue,
                .cursor: NSCursor.pointingHand,
            ]
            textView.setAccessibilityLabel("Message Body")
            return textView
        }()

        func observe(_ clipView: NSClipView) {
            observers.append(NotificationCenter.default.addObserver(
                forName: NSView.frameDidChangeNotification, object: clipView, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.document?.layoutContent() }
            })
        }

        deinit {
            observers.forEach(NotificationCenter.default.removeObserver)
        }

        func textDidChange(_ notification: Notification) {
            guard !isApplying, let storage = textView.textStorage else { return }
            parent?.onChange(NSAttributedString(attributedString: storage))
            parent?.controller.updateState()
            document?.layoutContent()
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            parent?.controller.updateState()
        }

        func textViewDidChangeTypingAttributes(_ notification: Notification) {
            parent?.controller.updateState()
        }
    }
}

/// The scroll view's document: the text view on top, the quoted original below it.
final class ComposeDocumentView: NSView {
    let textView: ComposeTextView
    private var quoteController: NSHostingController<QuoteView>?
    private var quoteView: NSView? { quoteController?.view }
    /// The quote's height for the width it was last measured at; measuring long text is slow.
    private var quoteMeasure: (width: CGFloat, height: CGFloat)?
    private var quote: QuotedOriginal?
    private var isLayingOut = false

    init(textView: ComposeTextView) {
        self.textView = textView
        super.init(frame: .zero)
        addSubview(textView)
        textView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(textFrameChanged), name: NSView.frameDidChangeNotification, object: textView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var isFlipped: Bool { true }

    @objc private func textFrameChanged() {
        layoutContent()
    }

    func setQuote(_ quoted: QuotedOriginal?, onRemove: @escaping () -> Void) {
        guard quoted != quote else { return }
        quote = quoted
        quoteView?.removeFromSuperview()
        quoteController = nil
        quoteMeasure = nil
        if let quoted {
            let controller = NSHostingController(rootView: QuoteView(quoted: quoted, onRemove: onRemove))
            controller.sizingOptions = []
            controller.view.translatesAutoresizingMaskIntoConstraints = true
            addSubview(controller.view)
            quoteController = controller
        }
        layoutContent()
    }

    /// Text view as wide as the visible area and at least as tall as it (or a few lines
    /// when a quote follows); the quote directly below it.
    func layoutContent() {
        guard !isLayingOut, let clip = enclosingScrollView?.contentView else { return }
        isLayingOut = true
        defer { isLayingOut = false }
        let width = clip.bounds.width
        let visibleHeight = clip.bounds.height

        textView.minSize = NSSize(width: 0, height: quoteView == nil ? visibleHeight : 90)
        textView.maxSize = NSSize(width: width, height: .greatestFiniteMagnitude)
        if textView.frame.width != width {
            textView.setFrameSize(NSSize(width: width, height: textView.frame.height))
        }
        textView.sizeToFit()
        textView.setFrameOrigin(.zero)

        var height = textView.frame.height
        if let quoteController {
            let quoteHeight: CGFloat
            if let quoteMeasure, quoteMeasure.width == width {
                quoteHeight = quoteMeasure.height
            } else {
                let size = quoteController.sizeThatFits(in: NSSize(width: width, height: .greatestFiniteMagnitude))
                quoteHeight = ceil(size.height)
                quoteMeasure = (width, quoteHeight)
            }
            quoteController.view.frame = NSRect(x: 0, y: height, width: width, height: quoteHeight)
            height += quoteHeight
        }
        let size = NSSize(width: width, height: max(height, visibleHeight))
        if frame.size != size { setFrameSize(size) }
    }

    /// Clicks below the text and quote put the insertion point at the end of the text.
    override func mouseDown(with event: NSEvent) {
        guard textView.isEditable else { return }
        window?.makeFirstResponder(textView)
        let quoteTop = quoteView?.frame.minY ?? .greatestFiniteMagnitude
        if convert(event.locationInWindow, from: nil).y < quoteTop {
            textView.setSelectedRange(NSRange(location: (textView.string as NSString).length, length: 0))
        }
    }
}

// MARK: - Quote

/// The original message of a reply or forward, read-only below the editor: the attribution
/// in secondary text, then the original's text behind a thin bar, like Apple Mail.
struct QuoteView: View {
    let quoted: QuotedOriginal
    let onRemove: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(quoted.attribution.trimmingCharacters(in: .whitespacesAndNewlines))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button(quoted.isForward ? "Remove Forwarded Message" : "Remove Quote", action: onRemove)
                    .buttonStyle(.plain)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
            HStack(alignment: .top, spacing: 10) {
                RoundedRectangle(cornerRadius: 1, style: .continuous)
                    .fill(Color.accentColor.opacity(0.55))
                    .frame(width: 2)
                Text(Self.trimmed(quoted.text))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .font(.body)
        .textSelection(.enabled)
        .padding(.horizontal, 16)
        .padding(.top, 4)
        .padding(.bottom, 20)
    }

    /// Very long originals are cut so the compose window stays responsive; the whole
    /// original is still sent.
    private static func trimmed(_ text: String) -> String {
        let limit = 20_000
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard body.count > limit else { return body }
        return String(body.prefix(limit)) + "\n…"
    }
}
