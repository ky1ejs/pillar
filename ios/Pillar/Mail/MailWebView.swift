import SwiftUI
import UIKit
import WebKit

/// A message's HTML as the web view loads it, and the two locks that keep it off the network (decision 0054).
///
/// FR-25: nothing in a mail makes a request. A content rule list blocks every load with a `scheme://` URL (http,
/// https, ws, ftp, file) before it starts, and a content security policy put in front of the mail allows nothing
/// but inline styles and `data:` URLs. FR-26: content JavaScript is off for the web view, and the policy allows no
/// script either. A later task that loads remote content on a tap (PILLAR-122) swaps both for that one message.
enum MailHTML {
    /// The policy every mail is loaded under: no script, no frame, no form, no remote anything.
    static let contentSecurityPolicy = [
        "default-src 'none'", "style-src 'unsafe-inline'", "img-src data:", "font-src data:", "media-src data:",
        "form-action 'none'", "base-uri 'none'",
    ].joined(separator: "; ")

    /// The content rule list: block every load whose URL has an authority (`scheme://`). The mail itself is
    /// `about:blank`, and `data:` URLs have none, so both still load.
    static let blockingRules = #"[{"trigger":{"url-filter":"^[a-z0-9+.-]+://"},"action":{"type":"block"}}]"#

    /// What goes in front of a mail's own markup: the policy, no DNS prefetch, a page as wide as the screen, light
    /// colours (the mail's own colours assume a light page), and images no wider than the page.
    private static let head = """
        <meta http-equiv="Content-Security-Policy" content="\(contentSecurityPolicy)">\
        <meta http-equiv="x-dns-prefetch-control" content="off">\
        <meta name="viewport" content="width=device-width, initial-scale=1">\
        <meta name="color-scheme" content="light">\
        <style>html{-webkit-text-size-adjust:100%}body{margin:0;overflow-wrap:break-word}\
        img{max-width:100%;height:auto}</style>
        """

    /// The document the web view loads for a mail's HTML: `head` first, so the policy is in force before any of
    /// the mail's own markup is parsed. A doctype stays first, so the mail keeps the mode it asked for.
    static func document(_ html: String) -> String {
        let start = html.drop { $0.isWhitespace }
        if start.prefix(9).lowercased() == "<!doctype", let end = start.firstIndex(of: ">") {
            let after = start.index(after: end)
            return String(start[..<after]) + head + String(start[after...])
        }
        return head + html
    }
}

/// What a navigation in a mail's web view does.
enum MailNavigation: Equatable {
    /// The mail's own document, as the web view first loads it.
    case load
    /// A tapped web link: it opens in the system browser, never in the mail.
    case openInBrowser(URL)
    /// Anything else: other links (`mailto:` until compose exists, `javascript:`), frames, forms, refreshes.
    case ignore

    /// The rule: only the first load of the mail's own document goes ahead in the web view.
    static func decide(_ url: URL?, type: WKNavigationType, isMainFrame: Bool) -> MailNavigation {
        guard let url else { return .ignore }
        let scheme = url.scheme?.lowercased()
        if type == .linkActivated {
            return scheme == "http" || scheme == "https" ? .openInBrowser(url) : .ignore
        }
        // `loadHTMLString(_:baseURL: nil)` loads the mail as `about:blank`.
        if type == .other, isMainFrame, url.absoluteString == "about:blank" { return .load }
        return .ignore
    }
}

/// One web view showing one mail's HTML, sized to its content: the view's height follows the page's.
@MainActor
final class MailWebPage: NSObject, WKNavigationDelegate {
    let webView: WKWebView
    /// The page's height, each time it changes.
    var onHeight: ((CGFloat) -> Void)?
    private let open: @MainActor (URL) -> Void
    private var sizeObservation: NSKeyValueObservation?
    private var loading: [CheckedContinuation<Void, Never>] = []

    init(open: @escaping @MainActor (URL) -> Void = { UIApplication.shared.open($0) }) {
        self.open = open
        let configuration = WKWebViewConfiguration()
        // No cookies, cache or storage kept between mails, or with anything else.
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        configuration.dataDetectorTypes = []
        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 1), configuration: configuration)
        super.init()
        webView.navigationDelegate = self
        // The thread's scroll view scrolls; the mail is as tall as its content and never scrolls inside.
        webView.scrollView.isScrollEnabled = false
        webView.scrollView.bounces = false
        webView.scrollView.showsVerticalScrollIndicator = false
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.isOpaque = true
        webView.backgroundColor = .white
        webView.scrollView.backgroundColor = .white
        webView.overrideUserInterfaceStyle = .light
        sizeObservation = webView.scrollView.observe(\.contentSize, options: [.new]) { [weak self] _, change in
            guard let height = change.newValue?.height else { return }
            MainActor.assumeIsolated { self?.onHeight?(height) }
        }
    }

    /// Loads `html` with remote content blocked, and returns once the page has loaded. Throws, loading nothing,
    /// if the content rule list can't be compiled: a mail is never shown without it.
    func load(_ html: String) async throws {
        let rules = try await Self.blockingRules()
        webView.configuration.userContentController.removeAllContentRuleLists()
        webView.configuration.userContentController.add(rules)
        await withCheckedContinuation { continuation in
            loading.append(continuation)
            webView.loadHTMLString(MailHTML.document(html), baseURL: nil)
        }
    }

    private static var compiled: Task<WKContentRuleList, any Error>?

    /// The content rule list, compiled once per launch.
    private static func blockingRules() async throws -> WKContentRuleList {
        if let compiled, let rules = try? await compiled.value { return rules }
        let task = Task { @MainActor in
            let list = try await WKContentRuleListStore.default().compileContentRuleList(
                forIdentifier: "pillar.mail.block-remote", encodedContentRuleList: MailHTML.blockingRules)
            guard let list else { throw CocoaError(.featureUnsupported) }
            return list
        }
        compiled = task
        return try await task.value
    }

    private func finishLoading() {
        let waiting = loading
        loading = []
        for continuation in waiting { continuation.resume() }
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        // A link with a target opens no frame: targetFrame is nil, and it is decided as the main frame's.
        let isMainFrame = action.targetFrame?.isMainFrame ?? true
        switch MailNavigation.decide(action.request.url, type: action.navigationType, isMainFrame: isMainFrame) {
        case .load:
            return .allow
        case .openInBrowser(let url):
            open(url)
            return .cancel
        case .ignore:
            return .cancel
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finishLoading() }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        finishLoading()
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
                 withError error: any Error) {
        finishLoading()
    }
}

/// A message's HTML body in the thread: a web view with scripts off and remote content blocked, as tall as the
/// mail. Shows the mail as plain text instead if the web view can't be made safe.
struct MailWebView: View {
    let html: String
    let accessibilityID: String
    @State private var height: CGFloat = 1
    @State private var failed = false

    var body: some View {
        if failed {
            Text(MessageText.plainText(fromHTML: html))
                .textSelection(.enabled)
                .accessibilityIdentifier(accessibilityID)
        } else {
            MailWebRepresentable(html: html, accessibilityID: accessibilityID, height: $height, failed: $failed)
                .frame(height: height)
        }
    }
}

private struct MailWebRepresentable: UIViewRepresentable {
    let html: String
    let accessibilityID: String
    @Binding var height: CGFloat
    @Binding var failed: Bool

    func makeCoordinator() -> MailWebPage { MailWebPage() }

    func makeUIView(context: Context) -> WKWebView {
        let page = context.coordinator
        page.webView.accessibilityIdentifier = accessibilityID
        page.onHeight = { height = $0 }
        let html = html, failed = $failed
        Task {
            do { try await page.load(html) } catch { failed.wrappedValue = true }
        }
        return page.webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        context.coordinator.onHeight = { height = $0 }
    }
}
