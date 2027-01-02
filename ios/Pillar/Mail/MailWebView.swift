import CryptoKit
import MailWeb
import PillarStore
import PillarSync
import SwiftUI
import WebKit
// Only the iPhone app builds this file. A macOS test target, PillarMacMailTests, builds it too, to run MailWebPageTests
// without a simulator (PILLAR-379): what differs is in `#if os(macOS)`, and the iPhone's code is unchanged.
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// When a mail that has just been measured is shown: once the images at its top are drawn, or after a short wait
/// (decision 0181). A mail's page is white until then, which flashes in a dark thread.
enum MailOpening {
    /// The longest a measured mail is held back for its images.
    static let imageWait: Duration = .milliseconds(100)

    /// The app's script, run in its own world as the body of an async function: returns once every image that starts
    /// above `bottom`, in CSS pixels, can be drawn or has failed, or after `limit` milliseconds. An image the check
    /// refused fails at once. One with no box, such as in a part the mail hides on a phone, isn't waited for.
    static let imagesScript = """
        const images = Array.from(Reflect.get(Document.prototype, 'images', document)).filter((image) =>
          Element.prototype.checkVisibility.call(image)
            && Element.prototype.getBoundingClientRect.call(image).top < bottom);
        const decoded = images.map((image) => HTMLImageElement.prototype.decode.call(image).catch(() => {}));
        await Promise.race([Promise.all(decoded), new Promise((done) => setTimeout(done, limit))]);
        """

    /// The same for the page itself: returns once it is laid out in a view `height` CSS pixels tall and has drawn a
    /// frame there, or after `limit` milliseconds. The second frame starts only when the first has been drawn.
    static let frameScript = """
        const end = performance.now() + limit;
        const frame = () => new Promise((done) => { requestAnimationFrame(done); setTimeout(done, limit); });
        while (Math.abs(window.innerHeight - height) > 2 && performance.now() < end) { await frame(); }
        await frame();
        await frame();
        """
}

/// One web view showing one mail's HTML, sized to its content (`MailHeight`) and zoomed out to fit its width
/// (`MailWidth`). If WebKit's content process ends,
/// as iOS does under memory pressure, it loads the mail again, up to three times for each `load(_:)`; after that it
/// reports `onGiveUp`. The count is not forgotten over time, only by loading again.
@MainActor
final class MailWebPage: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    let webView: WKWebView
    /// The page's height, each time it changes.
    var onHeight: ((CGFloat) -> Void)?
    /// Called once for each load, after its first height: the images at the mail's top are drawn, or `imageWait` is
    /// over. A view that shows the mail before then can flash the page's white background (`MailOpening`).
    var onReady: (() -> Void)?
    /// The last height reported, nil until the page is measured.
    private(set) var height: CGFloat?
    /// The scroll view's zoom at the load's first measurement, before the mail shows and a reader can pinch it.
    private var openingScale: CGFloat?
    /// Called when the content process ends and the page won't load the mail again, so the caller can show the
    /// mail another way instead of leaving a blank view.
    var onGiveUp: (() -> Void)?
    private let open: @MainActor (URL) -> Void
    /// The tracker hosts whose images never load, or nil for the list the app ships.
    private let trackers: TrackerHosts?
    /// Answers the `pillar-image:` URLs the check issues tokens for (decision 0069).
    private let remoteImages: RemoteImageSchemeHandler
    private let inlineImages: MailImageSchemeHandler
    /// What shows the page: the coordinator of the view that got it last (`KeptMailPages`).
    weak var owner: AnyObject?
    /// Set while the page is kept with no view showing it (`KeptMailPages`): called if its content process ends.
    private var onKeptPageLost: (() -> Void)?
    private var sizeObservation: NSKeyValueObservation?
    private var loading: [CheckedContinuation<Void, Never>] = []
    /// The mail as last loaded, to load again after the content process ends.
    private var html: String?
    /// Attempts since the last uninterrupted stretch with a finished page.
    private var reloads = 0
    private var loadedAt: ContinuousClock.Instant?
    private let now: () -> ContinuousClock.Instant
    private static let maximumReloads = 3
    private static let recoveryInterval: Duration = .seconds(300)
    /// The view's width at the last measurement, nil until the page has loaded.
    private var measuredWidth: CGFloat?
    private var measurement = 0
    /// How far the current load is from `onReady`.
    private var opening = Opening.unmeasured
    /// Goes up with each load, so a wait from an earlier one reports nothing.
    private var load = 0
    private let imageWait: Duration

    private enum Opening { case unmeasured, waitingForImages, waitingForFrame, ready }

    /// The last measurement never saw a viewport as wide as the view, so it left the zoom alone: fit it again on
    /// the next content change, whatever the width.
    private var fitsAgain = false
    /// A measurement at this width has already set `fitsAgain`, so a viewport that never matches can't keep the
    /// page measuring: it is fitted again once per width, not on every content change.
    private var refitted = false
    /// Reads of a viewport that doesn't match the view, waited out before a measurement gives up fitting.
    private static let staleReads = 10
    #if DEBUG
    /// For tests: each time the content process ends, whether the page loads the mail again. It reports the
    /// decision itself, so a test can wait on it rather than on time.
    var onContentProcessEnd: ((_ reloading: Bool) -> Void)?
    /// For tests: false loads the next mail with no image check, to show that nothing remote loads without it.
    var checksRemoteImages = true
    /// For tests: whether a measurement is under way or a fit is still owed, so a test can wait for the page to settle
    /// rather than for a time (decision 0176). A measurement that a newer one replaces ends at its next step. One that
    /// gave up on a viewport that never matched the view reports its height and owes a fit (`fitsAgain`), which the next
    /// content change makes. So this goes false once the newest measurement has fitted the page and reported its
    /// height, or has given up a second time at the same width, when the page keeps its zoom until the width changes.
    /// The wait for the first images owes a measurement too, which it makes when it ends (decision 0181).
    var isMeasuring: Bool { measurementsUnderWay > 0 || fitsAgain || opening == .waitingForImages }
    private var measurementsUnderWay = 0
    #endif

    /// `images`: where the mail's `cid:` images come from, or nil to show none. `trackers`: the hosts whose images
    /// never load, or nil for the list the app ships (`TrackerHosts.txt`). `fetcher`: how approved remote images
    /// are fetched, or nil for the app's own (`RemoteImageFetcher`). `fetchSlots`: the places fetches wait for, or
    /// nil for the app's one set, which every page shares. `imageWait`: the longest `onReady` waits for images.
    init(open: @escaping @MainActor (URL) -> Void = MailWebPage.openInBrowser, images: MailImages? = nil,
         trackers: TrackerHosts? = nil, fetcher: (any RemoteImageFetching)? = nil,
         fetchSlots: RemoteImageFetchSlots? = nil, remoteImageCache: RemoteImageCache? = nil,
         imageWait: Duration = MailOpening.imageWait,
         now: @escaping () -> ContinuousClock.Instant = { .now }) {
        self.now = now
        self.imageWait = imageWait
        self.open = open
        self.trackers = trackers
        remoteImages = RemoteImageSchemeHandler(fetcher: fetcher ?? RemoteImageFetcher.shared,
                                                slots: fetchSlots ?? .shared, cache: remoteImageCache)
        inlineImages = MailImageSchemeHandler(images: images)
        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(inlineImages, forURLScheme: InlineImages.scheme)
        configuration.setURLSchemeHandler(remoteImages, forURLScheme: RemoteImages.scheme)
        // No cookies, cache or storage kept between mails, or with anything else.
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        #if !os(macOS)
        configuration.dataDetectorTypes = []
        #endif
        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 1), configuration: configuration)
        super.init()
        webView.navigationDelegate = self
        // Held weakly, as the controller holds its handlers for as long as the web view lives.
        configuration.userContentController.add(
            WeakScriptMessageHandler(self), contentWorld: .defaultClient, name: MailHeight.parsedMessage)
        configuration.userContentController.addScriptMessageHandler(
            RemoteImageCheck(self), contentWorld: .defaultClient, name: RemoteImages.messageName)
        #if os(macOS)
        // Not the iPhone's code: macOS's web view has no scroll view to stop or watch. Its page is light, as on the
        // iPhone, and a new frame stands in for a new content size, so it is measured again at a new width.
        webView.appearance = NSAppearance(named: .aqua)
        webView.underPageBackgroundColor = .white
        frameObservation = FrameObservation(of: webView) { [weak self] in self?.contentChanged() }
        #else
        // The thread's scroll view scrolls; the mail is as tall as its content and never scrolls inside.
        webView.scrollView.isScrollEnabled = false
        webView.scrollView.bounces = false
        webView.scrollView.showsVerticalScrollIndicator = false
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.isOpaque = true
        webView.backgroundColor = .white
        webView.scrollView.backgroundColor = .white
        webView.overrideUserInterfaceStyle = .light
        // A new content size is WebKit's sign it has laid the page out again, such as at a new width.
        sizeObservation = webView.scrollView.observe(\.contentSize) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.contentChanged() }
        }
        #endif
    }

    #if os(macOS)
    private var frameObservation: FrameObservation?

    static func openInBrowser(_ url: URL) { NSWorkspace.shared.open(url) }
    #else
    static func openInBrowser(_ url: URL) { UIApplication.shared.open(url) }
    #endif

    /// Loads `html` with the https images the check approves and nothing else remote, and returns once the page
    /// has loaded, approved images and all. Throws, loading nothing, if the tracker list can't be read or the
    /// content rule list can't be compiled: a mail is never shown without them.
    func load(_ html: String) async throws {
        reloads = 0
        try await show(html)
    }

    /// Whether the mail is loaded and measured with every image it asked for, so it can be shown again as it is.
    var isComplete: Bool {
        loadedAt != nil && height != nil && remoteImages.hasEveryImage && inlineImages.hasEveryImage
    }

    /// No view shows the page now. It reports nothing and isn't measured until `endKeeping()`, and if its content
    /// process ends it calls `onLost` rather than loading a mail nobody is reading.
    func beginKeeping(onLost: @escaping () -> Void) {
        onHeight = nil
        onReady = nil
        onGiveUp = nil
        onKeptPageLost = onLost
    }

    func endKeeping() { onKeptPageLost = nil }

    /// Undoes the reader's pinch zoom, so the mail opens again as a new page would. `pageZoom`, which fits a wide mail
    /// to the view, stays.
    func undoReaderZoom() {
        #if !os(macOS)
        let scrollView = webView.scrollView
        guard let openingScale, scrollView.zoomScale != openingScale || scrollView.contentOffset != .zero else { return }
        scrollView.setZoomScale(openingScale, animated: false)
        scrollView.contentOffset = .zero
        #endif
    }

    private func show(_ html: String) async throws {
        let trackers = try trackers ?? Self.bundledTrackers.get()
        let rules = try await Self.ruleList(MailHTML.rules)
        self.html = html
        loadedAt = nil
        openingScale = nil
        opening = .unmeasured
        load += 1
        measuredWidth = nil
        measurement += 1
        fitsAgain = false
        refitted = false
        webView.pageZoom = 1
        let controller = webView.configuration.userContentController
        controller.removeAllContentRuleLists()
        controller.add(rules)
        // A new token for the hold, and none of the last load's tokens left: each load is checked afresh.
        let hold = remoteImages.begin(trackers: trackers)
        inlineImages.begin()
        controller.removeAllUserScripts()
        // Restore the viewport before the image check reads layout, and before the parsed message measures it.
        controller.addUserScript(WKUserScript(
            source: MailHTML.viewport, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        var checks = true
        #if DEBUG
        checks = checksRemoteImages
        #endif
        if checks {
            controller.addUserScript(WKUserScript(
                source: RemoteImages.script(hold: hold), injectionTime: .atDocumentEnd, forMainFrameOnly: true,
                in: .defaultClient))
        }
        // After the check, which reads every declared size before its first `await`, so the held boxes' styles
        // never reach it.
        controller.addUserScript(WKUserScript(
            source: MailHTML.heldImages, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        #if DEBUG
        if !checks {
            controller.addUserScript(WKUserScript(
                source: MailHeight.parsedScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true,
                in: .defaultClient))
        }
        #endif
        await withCheckedContinuation { continuation in
            loading.append(continuation)
            webView.loadHTMLString(MailHTML.document(html), baseURL: nil)
        }
    }

    /// The check's message: its references, answered with a decision and tokens for each, or that it is done.
    fileprivate func checkRemoteImages(_ message: WKScriptMessage) async -> Any? {
        guard message.frameInfo.isMainFrame else { return nil }
        if let body = message.body as? [String: Any], body["done"] != nil {
            remoteImages.release()
            return nil
        }
        let references = RemoteImages.references(from: message.body)
        let decisions = RemoteImages.decide(references, trackers: remoteImages.trackers)
        let replies = zip(references, decisions).map { reference, decision in
            let tokens = decision.allowed.map { url -> Any in url.map { remoteImages.token(for: $0) } ?? NSNull() }
            let ratioURL: URL?
            if case .image(_, _, nil, let sources) = reference.kind, sources.isEmpty,
               decision.allowed.count == 1 {
                ratioURL = decision.allowed[0]
            } else {
                ratioURL = nil
            }
            return (pixel: decision.isPixel, tokens: tokens, ratioURL: ratioURL)
        }
        let hints = await remoteImages.knownDimensions(for: replies.compactMap(\.ratioURL))
        return replies.map { reply -> [String: Any] in
            var answer: [String: Any] = ["pixel": reply.pixel, "tokens": reply.tokens]
            if let url = reply.ratioURL, let dimensions = hints[url] {
                answer["ratio"] = "\(dimensions.width) / \(dimensions.height)"
            }
            return answer
        }
    }

    /// The tracker list the app ships, read once per launch.
    private static let bundledTrackers = Result { try TrackerHosts.bundled() }

    /// Each content rule list by its JSON, compiled once per launch.
    private static var compiled: [String: Task<WKContentRuleList, any Error>] = [:]

    private static func ruleList(_ json: String) async throws -> WKContentRuleList {
        if let task = compiled[json], let rules = try? await task.value { return rules }
        let identifier = "pillar.mail.rules." + SHA256.hash(data: Data(json.utf8))
            .prefix(8).map { String(format: "%02x", $0) }.joined()
        let task = Task { @MainActor in
            let list = try await WKContentRuleListStore.default().compileContentRuleList(
                forIdentifier: identifier, encodedContentRuleList: json)
            guard let list else { throw CocoaError(.featureUnsupported) }
            return list
        }
        compiled[json] = task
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

    private func contentChanged() {
        guard onKeptPageLost == nil else { return }
        let newWidth = MailHeight.measuresAgain(measuredAt: measuredWidth, width: webView.bounds.width)
        guard fitsAgain || newWidth else { return }
        if newWidth { refitted = false }
        // At a new width the mail may fit at a larger zoom, or need a smaller one: fit it again from full size.
        webView.pageZoom = 1
        measure()
    }

    /// Fits the mail's width (`MailWidth`), then measures its content and reports the view's height, in points: the
    /// content's CSS height at the page's zoom. Only the newest measurement reports.
    private func measure() {
        measuredWidth = webView.bounds.width
        fitsAgain = false
        measurement += 1
        let this = measurement
        #if DEBUG
        measurementsUnderWay += 1
        #endif
        Task {
            #if DEBUG
            defer { measurementsUnderWay -= 1 }
            #endif
            // A zoomed-out page lays out wider, which can widen the content again, so zoom up to three times. A
            // read whose viewport isn't yet the view's width is from mid-resize: wait for the next frame and read
            // again, and if it never matches, keep the zoom and fit again on the next content change,
            // once for each width.
            var zooms = 0
            var stale = 0
            var capped = false
            while zooms < 3 {
                let value = try? await webView.evaluateJavaScript(MailWidth.script, in: nil, contentWorld: .defaultClient)
                guard this == measurement else { return }
                guard let widths = value as? [NSNumber], widths.count == 3 else { break }
                let viewport = widths[1].doubleValue
                guard MailWidth.viewportMatches(viewport, at: webView.pageZoom, width: webView.bounds.width) else {
                    stale += 1
                    if stale >= Self.staleReads {
                        fitsAgain = !refitted
                        refitted = true
                        break
                    }
                    try? await Task.sleep(for: .milliseconds(20))
                    guard this == measurement else { return }
                    continue
                }
                let zoom = MailWidth.zoom(content: widths[0].doubleValue, viewport: viewport, at: webView.pageZoom)
                // Too wide at full size, or capped by an earlier measurement: work its caps out afresh before any
                // zoom, then read the widths again.
                if !capped, webView.pageZoom == 1, zoom != 1 || widths[2].intValue > 0 {
                    capped = true
                    _ = try? await webView.evaluateJavaScript(
                        MailWidth.capScript, in: nil, contentWorld: .defaultClient)
                    guard this == measurement else { return }
                    continue
                }
                if zoom == webView.pageZoom { break }
                webView.pageZoom = zoom
                zooms += 1
            }
            let value = try? await webView.evaluateJavaScript(MailHeight.script, in: nil, contentWorld: .defaultClient)
            guard this == measurement, let measured = (value as? NSNumber)?.doubleValue else { return }
            let height = MailHeight.height(measured: measured * webView.pageZoom)
            self.height = height
            #if !os(macOS)
            openingScale = openingScale ?? webView.scrollView.zoomScale
            #endif
            onHeight?(height)
            openAfterMeasuring(height)
        }
    }

    /// Moves the load towards `onReady` after a measurement: the first one starts the wait for the images, and the
    /// one made once they have arrived, which can have changed the height, the wait for a frame drawn at that height.
    private func openAfterMeasuring(_ height: CGFloat) {
        let this = load, limit = imageWait / .milliseconds(1)
        switch opening {
        case .unmeasured:
            opening = .waitingForImages
            Task { [weak self, imageWait] in
                try? await Task.sleep(for: imageWait)
                self?.becomeReady(load: this)
            }
            let bottom = (webView.window?.frame.height ?? 1_000) / webView.pageZoom
            Task {
                _ = try? await webView.callAsyncJavaScript(
                    MailOpening.imagesScript, arguments: ["bottom": bottom, "limit": limit], in: nil,
                    contentWorld: .defaultClient)
                guard this == load, opening == .waitingForImages else { return }
                opening = .waitingForFrame
                measure()
            }
        case .waitingForFrame:
            let cssHeight = height / webView.pageZoom
            Task {
                _ = try? await webView.callAsyncJavaScript(
                    MailOpening.frameScript, arguments: ["height": cssHeight, "limit": limit], in: nil,
                    contentWorld: .defaultClient)
                becomeReady(load: this)
            }
        case .waitingForImages, .ready:
            break
        }
    }

    private func becomeReady(load: Int) {
        guard load == self.load, opening != .ready else { return }
        opening = .ready
        onReady?()
    }

    /// The mail's markup is parsed: measure it now, before its images have loaded. The finished load measures again.
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == MailHeight.parsedMessage, message.frameInfo.isMainFrame else { return }
        measure()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loadedAt = now()
        measure()
        finishLoading()
    }

    /// iOS ended WebKit's content process, and the page is gone: load the mail again, rule list first.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        finishLoading()
        if let onKeptPageLost {
            onKeptPageLost()
            return
        }
        if let loadedAt, loadedAt.duration(to: now()) >= Self.recoveryInterval {
            reloads = 0
        }
        loadedAt = nil
        let reloading = html != nil && reloads < Self.maximumReloads
        #if DEBUG
        onContentProcessEnd?(reloading)
        #endif
        guard reloading, let html else {
            if html != nil { onGiveUp?() }
            return
        }
        reloads += 1
        Task {
            do { try await show(html) } catch { onGiveUp?() }
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        navigationFailed()
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
                 withError error: any Error) {
        navigationFailed()
    }

    private func navigationFailed() {
        finishLoading()
        measurement += 1
        measuredWidth = nil
        fitsAgain = false
        onGiveUp?()
    }
}

/// Passes the image check's messages on to a page it holds weakly, and its answer back to the check.
@MainActor
private final class RemoteImageCheck: NSObject, WKScriptMessageHandlerWithReply {
    private weak var page: MailWebPage?

    init(_ page: MailWebPage) {
        self.page = page
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
        Task { replyHandler(await page?.checkRemoteImages(message), nil) }
    }
}

/// Passes script messages on to a handler it holds weakly, so the web view's configuration doesn't keep its page.
@MainActor
private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    private weak var target: (any WKScriptMessageHandler)?

    init(_ target: any WKScriptMessageHandler) {
        self.target = target
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(controller, didReceive: message)
    }
}

#if os(macOS)
/// Watches a view's frame for its page, and stops watching when the page lets it go, as the iPhone's
/// `NSKeyValueObservation` does. Notification center keeps a block's registration until it is removed, so dropping
/// the token alone would leave one behind for each page.
private final class FrameObservation {
    private let token: any NSObjectProtocol

    @MainActor
    init(of view: NSView, onChange: @escaping @MainActor @Sendable () -> Void) {
        view.postsFrameChangedNotifications = true
        token = NotificationCenter.default.addObserver(
            forName: NSView.frameDidChangeNotification, object: view, queue: .main
        ) { _ in
            MainActor.assumeIsolated { onChange() }
        }
    }

    deinit {
        NotificationCenter.default.removeObserver(token)
    }
}
#endif

#if !os(macOS)
/// A message's HTML body in the thread: a web view with scripts off, https images that aren't likely tracking
/// pixels loaded through the app, and all other remote content blocked, as tall as the mail. Shows the mail as plain text instead if the web view
/// can't be made safe, or has stopped loading the mail after its content process ended too often.
struct MailWebView<Footer: View>: View {
    let html: String
    let accessibilityID: String
    /// Where its `cid:` images come from (FR-27), or nil to show none.
    var images: MailImages?
    var remoteImageCache: RemoteImageCache?
    #if DEBUG
    /// Tests: how remote images are fetched, or nil for the app's own way.
    var fetcher: (any RemoteImageFetching)?
    /// Tests: the longest the mail is held back for its images.
    var imageWait = MailOpening.imageWait
    #endif
    @ViewBuilder var footer: () -> Footer
    @Environment(\.keptMailPages) private var keptPages
    @State private var measuredHeight: CGFloat?
    /// Whether the mail can show without a flash of its background (`MailOpening`).
    @State private var ready = false
    @State private var reopened = ReopenedMailPage()
    @State private var failed = false
    #if DEBUG
    /// Tests: told the text the fallback shows when it appears. SwiftUI's `Text` has no view or accessibility
    /// element a hosted test can read while no assistive technology runs.
    var onFallbackShown: ((String) -> Void)?
    #endif

    private var pageKey: KeptMailPages.Key {
        KeptMailPages.Key(messageID: images?.messageID ?? accessibilityID, html: html, parts: images?.parts ?? [])
    }

    var body: some View {
        // A kept page's height is known before its view is made, so the view starts at its full size.
        let keptHeight = reopened.height(of: pageKey, in: keptPages)
        let height = measuredHeight ?? keptHeight
        // A kept page is drawn already. A new one has its full height before it shows, so it is drawn at that height.
        let shows = height != nil && (ready || keptHeight != nil)
        VStack(alignment: .leading, spacing: 6) {
            if failed {
                let text = HTMLText.plainText(fromHTML: html)
                PlainMailText(text: text)
                    .accessibilityIdentifier(accessibilityID)
                    .padding(.top, 4)
                    .padding(.horizontal)
                    #if DEBUG
                    .onAppear { onFallbackShown?(text) }
                    #endif
                footer()
            } else {
                // Start the page immediately at its real width. The first measurement sizes the web view, and it
                // shows with its footer once its images are drawn, or soon after when they are slow.
                MailWebRepresentable(
                    html: html, accessibilityID: accessibilityID, makePage: makePage, keptPages: keptPages,
                    pageKey: pageKey, reopened: reopened, height: $measuredHeight, ready: $ready, failed: $failed)
                    .frame(height: height ?? 28)
                    .opacity(shows ? 1 : 0)
                    .accessibilityHidden(!shows)
                    .overlay {
                        if !shows {
                            Color.clear
                                .accessibilityElement()
                                .accessibilityLabel("Loading message")
                        }
                    }
                    .padding(.top, 4)
                if shows { footer() }
            }
        }
    }

    private func makePage() -> MailWebPage {
        #if DEBUG
        MailWebPage(images: images, fetcher: fetcher, remoteImageCache: remoteImageCache, imageWait: imageWait)
        #else
        MailWebPage(images: images, remoteImageCache: remoteImageCache)
        #endif
    }
}

/// The kept page a `MailWebView` reopens with, taken once, when its body first asks for the height.
@MainActor
private final class ReopenedMailPage {
    private var asked = false
    private var page: MailWebPage?
    private var height: CGFloat?

    func height(of key: KeptMailPages.Key, in keptPages: KeptMailPages?) -> CGFloat? {
        if !asked {
            asked = true
            page = keptPages?.take(key)
            height = page?.height
        }
        return height
    }

    /// Hands the page to the view that shows it, once.
    func claim() -> MailWebPage? {
        defer { page = nil }
        return page
    }
}

private struct MailWebRepresentable: UIViewRepresentable {
    /// The page the view shows, and what `KeptMailPages` needs to keep it afterwards.
    @MainActor
    final class Coordinator {
        let page: MailWebPage
        let isReopened: Bool
        let key: KeptMailPages.Key
        let keptPages: KeptMailPages?
        let generation: Int

        init(page: MailWebPage, isReopened: Bool, key: KeptMailPages.Key, keptPages: KeptMailPages?) {
            self.page = page
            self.isReopened = isReopened
            self.key = key
            self.keptPages = keptPages
            generation = keptPages?.generation ?? 0
            keptPages?.show(page, for: key, owner: self)
        }
    }

    let html: String
    let accessibilityID: String
    let makePage: @MainActor () -> MailWebPage
    let keptPages: KeptMailPages?
    let pageKey: KeptMailPages.Key
    let reopened: ReopenedMailPage
    @Binding var height: CGFloat?
    @Binding var ready: Bool
    @Binding var failed: Bool

    func makeCoordinator() -> Coordinator {
        // The second look is for a view made again in the same thread, such as one scrolled back into it.
        let kept = reopened.claim() ?? keptPages?.take(pageKey)
        return Coordinator(page: kept ?? makePage(), isReopened: kept != nil,
                           key: pageKey, keptPages: keptPages)
    }

    func makeUIView(context: Context) -> WKWebView {
        let page = context.coordinator.page
        page.webView.accessibilityIdentifier = accessibilityID
        page.onHeight = { height = $0 }
        page.onReady = { ready = true }
        let html = html, failed = $failed, ready = $ready
        page.onGiveUp = { failed.wrappedValue = true }
        if context.coordinator.isReopened {
            // A page made again in the same thread may have been drawn while no view was listening.
            Task { ready.wrappedValue = true }
            return page.webView
        }
        Task {
            do { try await page.load(html) } catch { failed.wrappedValue = true }
        }
        return page.webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        let coordinator = context.coordinator
        // A closing thread's page may be in the thread opened after it by now.
        guard coordinator.keptPages == nil || coordinator.page.owner === coordinator else { return }
        coordinator.page.onHeight = { height = $0 }
        coordinator.page.onReady = { ready = true }
    }

    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        coordinator.keptPages?.keep(coordinator.page, for: coordinator.key, owner: coordinator,
                                    generation: coordinator.generation)
    }
}
#endif
