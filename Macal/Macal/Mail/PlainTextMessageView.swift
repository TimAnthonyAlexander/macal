import AppKit
import SwiftUI

/// A plain-text body: selectable, links detected and clickable, colors following the
/// system appearance.
struct PlainTextMessageView: NSViewRepresentable {
    let text: String
    let pageScroll: PageScrollRequest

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
            textView.linkTextAttributes = [
                .foregroundColor: NSColor.linkColor,
                .underlineStyle: NSUnderlineStyle.single.rawValue,
                .cursor: NSCursor.pointingHand,
            ]
            textView.setAccessibilityLabel("Message")
        }
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        let coordinator = context.coordinator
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

    final class Coordinator {
        var shownText: String?
        var lastScrollID = 0
    }

    private static func attributed(_ text: String) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 2
        let result = NSMutableAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: NSFont.systemFontSize),
            .foregroundColor: NSColor.textColor,
            .paragraphStyle: paragraph,
        ])
        if let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) {
            for match in detector.matches(in: text, range: NSRange(location: 0, length: (text as NSString).length)) {
                if let url = match.url {
                    result.addAttribute(.link, value: url, range: match.range)
                }
            }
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
