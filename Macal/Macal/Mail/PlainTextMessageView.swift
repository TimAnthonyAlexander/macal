import AppKit
import MacalKit
import SwiftUI

/// A plain-text body: selectable, links and dates detected and clickable, colors following
/// the system appearance. Links open in the browser; dates call `onDate`.
struct PlainTextMessageView: NSViewRepresentable {
    let text: String
    let pageScroll: PageScrollRequest
    var onDate: (DateLink) -> Void = { _ in }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSTextView.scrollableTextView()
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        if let textView = scrollView.documentView as? NSTextView {
            textView.isEditable = false
            textView.isSelectable = true
            textView.drawsBackground = false
            textView.textContainerInset = NSSize(width: 16, height: 14)
            textView.isAutomaticLinkDetectionEnabled = false
            // Each link carries its own look (see `attributed`): web links blue, dates dotted.
            textView.linkTextAttributes = [.cursor: NSCursor.pointingHand]
            textView.delegate = context.coordinator
            textView.setAccessibilityLabel("Message")
        }
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        coordinator.onDate = onDate
        if coordinator.shownText != text, let textView = scrollView.documentView as? NSTextView {
            coordinator.shownText = text
            textView.textStorage?.setAttributedString(Self.attributed(text))
            textView.scroll(.zero)
        }
        if pageScroll.id != coordinator.lastScrollID {
            coordinator.lastScrollID = pageScroll.id
            Self.scrollPage(scrollView, direction: pageScroll.direction)
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var shownText: String?
        var lastScrollID = 0
        var onDate: (DateLink) -> Void = { _ in }

        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            guard let url = link as? URL, let date = DateLink(url: url) else { return false }
            onDate(date)
            return true
        }
    }

    private static func attributed(_ text: String) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 2
        let result = NSMutableAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: NSFont.systemFontSize),
            .foregroundColor: NSColor.textColor,
            .paragraphStyle: paragraph,
        ])
        let found = DateDetection.detect(in: text)
        for link in found.links {
            result.addAttributes([
                .link: link.url,
                .foregroundColor: NSColor.linkColor,
                .underlineStyle: NSUnderlineStyle.single.rawValue,
            ], range: link.range)
        }
        for date in found.dates {
            result.addAttributes([
                .link: date.link.url,
                .underlineStyle: NSUnderlineStyle.single.rawValue | NSUnderlineStyle.patternDot.rawValue,
                .underlineColor: NSColor.secondaryLabelColor,
            ], range: date.range)
        }
        return result
    }

    private static func scrollPage(_ scrollView: NSScrollView, direction: Int) {
        let clip = scrollView.contentView
        guard let document = scrollView.documentView else { return }
        let maxY = max(0, document.frame.height - clip.bounds.height)
        let step = clip.bounds.height * 0.9 * CGFloat(direction)
        let y = min(max(clip.bounds.origin.y + step, 0), maxY)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.2
            clip.animator().setBoundsOrigin(NSPoint(x: clip.bounds.origin.x, y: y))
        }
        scrollView.reflectScrolledClipView(clip)
    }
}
