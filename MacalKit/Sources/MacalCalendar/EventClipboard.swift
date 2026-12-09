import Foundation

/// The calendar's in-app clipboard: the last copied or cut event, valid while the system
/// pasteboard still holds the plain text that was put there for it.
///
/// Once anything else is copied (in any app), the pasteboard text differs and the event is no
/// longer pasted.
public struct EventClipboard<Item: Sendable>: Sendable {
    public private(set) var item: Item?
    private var text: String?

    public init() {}

    /// Remembers `item`, copied along with `text` on the system pasteboard.
    public mutating func store(_ item: Item, text: String) {
        self.item = item
        self.text = text
    }

    /// The event to paste, or nil when nothing was copied or the pasteboard holds something else.
    public func item(forPasteboardText current: String?) -> Item? {
        guard let item, let text, text == current else { return nil }
        return item
    }
}
