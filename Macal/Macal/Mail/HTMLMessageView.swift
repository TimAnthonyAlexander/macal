import AppKit
import MacalKit
import SwiftUI
import WebKit

/// Renders an HTML body safely: no JavaScript, remote content blocked by a content rule list
/// until the user allows it, cid: images served from the message's own parts, and every
/// link opened in the default browser instead of inside the view. Dates in the text become
/// links that call `onDate`.
struct HTMLMessageView: NSViewRepresentable {
    typealias InlineImageResolver = (_ contentID: String) async -> (data: Data, mimeType: String)?

    /// Changes when a different message is shown.
    let documentID: String
    let html: String
    let allowsRemoteContent: Bool
    let pageScroll: PageScrollRequest
    let resolveInlineImage: InlineImageResolver
    var onDate: (DateLink) -> Void = { _ in }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WKWebView { context.coordinator.webView }

    func updateNSView(_ webView: WKWebView, context: Context) {
        let coordinator = context.coordinator
        coordinator.onDate = onDate
        coordinator.schemeHandler.resolve = resolveInlineImage
        coordinator.load(.init(documentID: documentID, allowsRemoteContent: allowsRemoteContent), html: html)
        coordinator.scroll(pageScroll)
    }

    static func dismantleNSView(_ webView: WKWebView, coordinator: Coordinator) {
        coordinator.loadTask?.cancel()
        webView.stopLoading()
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        struct LoadKey: Equatable {
            let documentID: String
            let allowsRemoteContent: Bool
        }

        let webView: WKWebView
        let schemeHandler = InlineImageSchemeHandler()
        var onDate: (DateLink) -> Void = { _ in }
        fileprivate var loadTask: Task<Void, Never>?
        private var loadedKey: LoadKey?
        private var lastScrollID = 0

        override init() {
            let configuration = WKWebViewConfiguration()
            configuration.defaultWebpagePreferences.allowsContentJavaScript = false
            configuration.websiteDataStore = .nonPersistent()
            configuration.setURLSchemeHandler(schemeHandler, forURLScheme: InlineImageSchemeHandler.scheme)
            configuration.suppressesIncrementalRendering = true
            webView = WKWebView(frame: .zero, configuration: configuration)
            super.init()
            webView.navigationDelegate = self
            webView.uiDelegate = self
            webView.allowsBackForwardNavigationGestures = false
            webView.allowsMagnification = true
            webView.setValue(false, forKey: "drawsBackground")
            webView.setAccessibilityLabel("Message")
        }

        func load(_ key: LoadKey, html: String) {
            guard key != loadedKey else { return }
            loadedKey = key
            loadTask?.cancel()
            webView.underPageBackgroundColor = MessageHTML.hasOwnStyling(html) ? .white : .clear
            loadTask = Task { [weak self] in
                let document = MessageHTML.document(for: await Self.linkingDates(html))
                guard let self, !Task.isCancelled else { return }
                let controller = webView.configuration.userContentController
                controller.removeAllContentRuleLists()
                if !key.allowsRemoteContent {
                    // Fail closed: without the blocker, show nothing rather than leak a request.
                    guard let blocker = await RemoteContentBlocker.ruleList() else {
                        webView.loadHTMLString(MessageHTML.blockerUnavailableNotice, baseURL: nil)
                        return
                    }
                    guard !Task.isCancelled else { return }
                    controller.add(blocker)
                }
                guard !Task.isCancelled else { return }
                webView.loadHTMLString(document.html, baseURL: nil)
            }
        }

        /// Off the main thread: long newsletters have thousands of text runs to scan.
        @concurrent private nonisolated static func linkingDates(_ html: String) async -> String {
            HTMLDateLinker.link(html)
        }

        func scroll(_ request: PageScrollRequest) {
            guard request.id != lastScrollID else { return }
            lastScrollID = request.id
            // App-evaluated script still runs with content JavaScript disabled.
            let script = "window.scrollBy({top: \(request.direction) * window.innerHeight * 0.9, behavior: 'smooth'})"
            webView.evaluateJavaScript(script, completionHandler: nil)
        }

        // MARK: WKNavigationDelegate

        func webView(
            _ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
        ) {
            guard let url = navigationAction.request.url else {
                decisionHandler(.cancel)
                return
            }
            // The document itself (loadHTMLString with no base URL) and jumps within it.
            if url.scheme == "about" {
                decisionHandler(.allow)
                return
            }
            if let date = DateLink(url: url) {
                if navigationAction.navigationType == .linkActivated { onDate(date) }
                decisionHandler(.cancel)
                return
            }
            if navigationAction.navigationType == .linkActivated {
                Self.openExternally(url)
            }
            decisionHandler(.cancel)
        }

        // MARK: WKUIDelegate

        /// target="_blank" links.
        func webView(
            _ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            if let url = navigationAction.request.url {
                if let date = DateLink(url: url) {
                    onDate(date)
                } else {
                    Self.openExternally(url)
                }
            }
            return nil
        }

        private static func openExternally(_ url: URL) {
            guard let scheme = url.scheme?.lowercased(), ["http", "https", "mailto"].contains(scheme) else { return }
            NSWorkspace.shared.open(url)
        }
    }
}

/// Serves `cid:` URLs from the message's inline parts.
final class InlineImageSchemeHandler: NSObject, WKURLSchemeHandler {
    static let scheme = "cid"

    var resolve: HTMLMessageView.InlineImageResolver?
    private var activeTasks = Set<ObjectIdentifier>()

    func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        let key = ObjectIdentifier(urlSchemeTask)
        activeTasks.insert(key)
        guard let url = urlSchemeTask.request.url, let resolve else {
            activeTasks.remove(key)
            urlSchemeTask.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        // cid:part1.abc@example.com, percent-encoded per RFC 2392.
        let contentID = (url.absoluteString.dropFirst(Self.scheme.count + 1)).removingPercentEncoding
            ?? String(url.absoluteString.dropFirst(Self.scheme.count + 1))
        Task {
            let result = await resolve(contentID)
            // WebKit forbids answering a task it has stopped.
            guard activeTasks.remove(key) != nil else { return }
            guard let result else {
                urlSchemeTask.didFailWithError(URLError(.fileDoesNotExist))
                return
            }
            urlSchemeTask.didReceive(URLResponse(
                url: url, mimeType: result.mimeType, expectedContentLength: result.data.count, textEncodingName: nil))
            urlSchemeTask.didReceive(result.data)
            urlSchemeTask.didFinish()
        }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {
        activeTasks.remove(ObjectIdentifier(urlSchemeTask))
    }
}

/// One compiled rule list that blocks every load except the message itself, data: and cid:.
enum RemoteContentBlocker {
    private static var cached: WKContentRuleList?

    // Content-blocker regexes have no alternation, so each allowed scheme is its own rule.
    private static let rules = """
        [
          {"trigger": {"url-filter": ".*"}, "action": {"type": "block"}},
          {"trigger": {"url-filter": "^about:"}, "action": {"type": "ignore-previous-rules"}},
          {"trigger": {"url-filter": "^data:"}, "action": {"type": "ignore-previous-rules"}},
          {"trigger": {"url-filter": "^cid:"}, "action": {"type": "ignore-previous-rules"}}
        ]
        """

    static func ruleList() async -> WKContentRuleList? {
        if let cached { return cached }
        let list = try? await WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "MacalBlockRemoteContent", encodedContentRuleList: rules)
        cached = list
        return list
    }
}

/// Wraps a message's HTML for display.
enum MessageHTML {
    struct Document {
        let html: String
        /// True when the message brings its own styling and is rendered as authored on white.
        let isLightPage: Bool
    }

    static let blockerUnavailableNotice =
        "<p style=\"font: -apple-system-body; color: gray; margin: 20px\">This message can’t be shown safely.</p>"

    /// Styled mail renders as authored on a white page in both appearances. Unstyled HTML
    /// follows the system appearance like plain text does.
    static func document(for html: String) -> Document {
        let isLightPage = hasOwnStyling(html)
        // Dates linked by `HTMLDateLinker` keep the text's color with a dotted underline.
        let dateLinks = "a[href^=\"\(DateLink.scheme):\"]{color:inherit;text-decoration:underline dotted}"
        let head =
            isLightPage
            ? """
            <meta name="color-scheme" content="light">\
            <style>:root{color-scheme:light}html{background:#fff}\
            body{margin:16px 20px;font-family:-apple-system,sans-serif;font-size:13px;overflow-wrap:break-word}\
            img{max-width:100%}\(dateLinks)</style>
            """
            : """
            <meta name="color-scheme" content="light dark">\
            <style>:root{color-scheme:light dark}html{background:transparent}\
            body{margin:16px 20px;font:-apple-system-body;overflow-wrap:break-word}\
            img{max-width:100%}\(dateLinks)</style>
            """
        // Insert after a leading doctype so the message keeps its rendering mode.
        let trimmed = html.drop { $0.isWhitespace }
        if trimmed.prefix(9).lowercased() == "<!doctype", let end = trimmed.firstIndex(of: ">") {
            let afterDoctype = trimmed.index(after: end)
            return Document(html: String(trimmed[..<afterDoctype]) + head + trimmed[afterDoctype...], isLightPage: isLightPage)
        }
        return Document(html: head + html, isLightPage: isLightPage)
    }

    static func hasOwnStyling(_ html: String) -> Bool {
        let lowered = html.lowercased()
        return ["<style", "style=", "bgcolor", "<font", " color="].contains { lowered.contains($0) }
    }

    /// Whether anything would load from the network: images, stylesheets, backgrounds, frames.
    static func hasRemoteContent(_ html: String) -> Bool {
        html.range(of: remotePattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static let remotePattern =
        #"(\b(src|srcset|background|poster|data)\s*=\s*["']?\s*(https?:)?//)|(url\(\s*["']?\s*(https?:)?//)|(<link\b[^>]*\bhref\s*=\s*["']?\s*(https?:)?//)|(@import\s+["']?\s*(https?:)?//)"#
}
