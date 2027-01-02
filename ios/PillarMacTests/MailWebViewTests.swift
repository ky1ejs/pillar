import AppKit
import MailWeb
import PillarStore
import PillarSync
import SwiftUI
import Testing
import WebKit

/// A mail's web view in the Mac app, in a scroll view as a thread has it. `MailWebTests`, in the modules' tests, has what
/// the page loads, runs and blocks, which needs no app.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct MailWebViewTests {
    /// A notification laid out in tables, with its banner in a part of its own.
    private static let html = OddMail.notification
    private static let images = MailImages(
        messageID: "m1",
        parts: [
            MessagePart(partID: "1", mimeType: "text/html", text: html, size: html.utf8.count),
            MessagePart(partID: "2", mimeType: "image/png", filename: "badge.png", size: FakeGmailServer.logo.count,
                        contentID: OddMail.notificationImage, isInline: true),
        ],
        cache: FakeAttachmentCache(bytes: ["m1": ["2": FakeGmailServer.logo]]))

    /// Light in both appearances, as on the iPhone, at its whole height, with its footer under it.
    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua])
    func aMailShowsAtItsHeight(appearance: NSAppearance.Name) async throws {
        let thread = ThreadWindow(html: Self.html, images: Self.images, appearance: appearance)
        defer { thread.close() }
        let mail = try await thread.mail()
        try await eventually { mail.bounds.height > 300 && thread.footers == 1 }
        #expect(mail.accessibilityIdentifier() == "mail-body")
        #expect(mail.underPageBackgroundColor.usingColorSpace(.sRGB)?.brightnessComponent == 1)
        try await eventually { try await run("String(document.images[0].naturalWidth)", in: mail) == "160" }
        // The whole mail, and no more than that, is in the view.
        try await eventually {
            let bottom = Double(try await run(
                "String(document.getElementById('footer-second').getBoundingClientRect().bottom)", in: mail)) ?? 0
            return bottom <= mail.bounds.height && mail.bounds.height < bottom + 60
        }
        try await thread.capture(named: appearance == .aqua ? "mail-light" : "mail-dark")
    }

    /// The thread's scroll view scrolls the mail: the web view is whole in it, and what scrolls goes straight on to it
    /// (`MacWebViewTests`).
    @Test func aLongMailIsScrolledByTheThread() async throws {
        let thread = ThreadWindow(html: (1...60).map { "<p>Paragraph \($0) of a long mail.</p>" }.joined())
        defer { thread.close() }
        let mail = try await thread.mail()
        try await eventually { mail.bounds.height > 1000 && thread.footers == 1 }
        let scrollView = try #require(mail.enclosingScrollView)
        try await eventually { (scrollView.documentView?.frame.height ?? 0) > mail.bounds.height }
        #expect(mail.bounds.height > scrollView.bounds.height)
    }

    /// A window made narrower or wider has the mail measured again.
    @Test func aMailFitsANewWidth() async throws {
        let words = String(repeating: "Words that wrap at the width of the window. ", count: 60)
        let thread = ThreadWindow(html: "<p>\(words)</p>")
        defer { thread.close() }
        let mail = try await thread.mail()
        // The thread's own scroll bar takes some of the width where macOS always shows it.
        try await eventually { thread.footers == 1 && mail.bounds.width > 600 }
        let wide = mail.bounds.height
        thread.width = 400
        try await eventually { mail.bounds.width <= 400 && mail.bounds.height > wide + 100 }
        let narrow = mail.bounds.height
        thread.width = 640
        try await eventually { mail.bounds.width > 600 && mail.bounds.height < narrow - 100 }
    }

    /// A link takes the app's tint, and a click on it goes to `open`, not into the mail.
    @Test func aClickedLinkOpensInTheBrowser() async throws {
        let link = "<body style='margin:0'><a id='link' style='display:block' href='https://www.example.com/fair'>The fair</a>"
        let thread = ThreadWindow(html: link)
        defer { thread.close() }
        let mail = try await thread.mail()
        try await eventually { thread.footers == 1 }
        #expect(try await run("getComputedStyle(document.getElementById('link')).color", in: mail) == "rgb(125, 95, 34)")
        mail.mouseDown(with: try mouse(.leftMouseDown, at: CGPoint(x: 20, y: 8), in: mail))
        mail.mouseUp(with: try mouse(.leftMouseUp, at: CGPoint(x: 20, y: 8), in: mail))
        try await eventually { !thread.opened.isEmpty }
        #expect(thread.opened == [URL(string: "https://www.example.com/fair")])
        #expect(try await run("document.getElementById('link').textContent", in: mail) == "The fair")
    }

    /// WebKit's menu for a link, without the items that do nothing here or fetch past the app's rules: "Download Linked
    /// File" asks the sender's server for the file, whatever the rule list says.
    @Test func theMenuOfALinkHasOnlyWhatAMailNeeds() async throws {
        let thread = ThreadWindow(html: "<body style='margin:0'><a style='display:block' href='https://www.example.com/'>Link</a>")
        defer { thread.close() }
        let mail = try await thread.mail()
        try await eventually { thread.footers == 1 }
        // Read once it is open, and closed at once: the run loop is the menu's own meanwhile.
        var items: [String]?
        let token = NotificationCenter.default.addObserver(
            forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil
        ) { note in
            nonisolated(unsafe) let menu = note.object as? NSMenu
            RunLoop.main.perform(inModes: [.eventTracking]) {
                MainActor.assumeIsolated {
                    items = menu?.items.filter { !$0.isSeparatorItem }.map { $0.identifier?.rawValue ?? $0.title }
                    menu?.cancelTrackingWithoutAnimation()
                }
            }
        }
        defer { NotificationCenter.default.removeObserver(token) }
        mail.rightMouseDown(with: try mouse(.rightMouseDown, at: CGPoint(x: 10, y: 8), in: mail))
        try await eventually { items != nil }
        // A force click on one fetches its page too.
        #expect(!mail.allowsLinkPreview)
        #expect(items?.contains("WKMenuItemIdentifierOpenLink") == true
            && items?.contains { $0.contains(/Download|Window|Highlight|Reload/) } == false, "\(items ?? [])")
    }

    /// FR-27: a mail that keeps ending WebKit's process is loaded again three times, then shown as text. The page is told of
    /// each end: no test signals a process on the Mac (0196).
    @Test func aMailThatKeepsEndingTheProcessShowsAsText() async throws {
        let thread = ThreadWindow(html: "<p>Hello</p>")
        defer { thread.close() }
        let mail = try await thread.mail()
        try await eventually { thread.footers == 1 && !mail.isLoading }
        for _ in 1...3 {
            _ = try await run("document.body.id = 'old'", in: mail)
            mail.navigationDelegate?.webViewWebContentProcessDidTerminate?(mail)
            try await eventually { try await run("String(document.body?.id)", in: mail) == "" && !mail.isLoading }
            #expect(mail.window != nil)
        }
        mail.navigationDelegate?.webViewWebContentProcessDidTerminate?(mail)
        // The text has a footer of its own.
        try await eventually { mail.window == nil && thread.footers == 2 }
    }

    /// Decision 0162 on the Mac: a mail opened again has the page it had, at its height at once.
    @Test func aMailOpenedAgainGetsItsPageBack() async throws {
        var erase: (@MainActor () -> Void)?
        let kept = KeptMailPages { erase = $0 }
        func open() -> ThreadWindow { ThreadWindow(html: Self.html, images: Self.images, kept: kept) }
        let first = open()
        let page = try await first.mail()
        try await eventually { page.bounds.height > 300 && !page.isLoading }
        first.close()
        try await eventually { kept.messageIDs == ["m1"] }

        let second = open()
        defer { second.close() }
        #expect(try await second.mail() === page)
        #expect(page.bounds.height > 300)
        #expect(kept.messageIDs.isEmpty)
        second.close()
        try await eventually { kept.messageIDs == ["m1"] }
        let drop = try #require(erase)
        drop()
        #expect(kept.messageIDs.isEmpty)
    }

    private func mouse(_ type: NSEvent.EventType, at point: CGPoint, in view: NSView) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(
            with: type, location: view.convert(point, to: nil), modifierFlags: [], timestamp: 0,
            windowNumber: view.window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
    }
}

/// What `script` gives as text, in the app's own world of the page.
@MainActor
private func run(_ script: String, in webView: WKWebView) async throws -> String {
    let value = try await webView.evaluateJavaScript(script, in: nil, contentWorld: .defaultClient)
    return value as? String ?? String(describing: value)
}

/// A window that isn't on screen, with one mail in a scroll view, under a line of the app's own text, with a footer.
@MainActor
private final class ThreadWindow {
    private(set) var opened: [URL] = []
    private(set) var footers = 0
    private let window: NSWindow

    init(html: String, images: MailImages? = nil, kept: KeptMailPages? = nil, appearance: NSAppearance.Name = .aqua) {
        window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 640, height: 520), styleMask: [.borderless], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance)
        window.contentView = NSHostingView(rootView: AnyView(ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Text("The thread's own header").font(.headline).padding()
                MailWebView(html: html, accessibilityID: "mail-body", images: images, open: { self.opened.append($0) }) {
                    Text("The thread's own footer").padding().onAppear { self.footers += 1 }
                }
            }
        }.background(Color(nsColor: .windowBackgroundColor)).environment(\.keptMailPages, kept)))
    }

    var width: CGFloat {
        get { window.frame.width }
        set { window.setContentSize(CGSize(width: newValue, height: 520)) }
    }

    /// Lets SwiftUI take its views down, as when another thread is shown in their place.
    func close() {
        (window.contentView as? NSHostingView<AnyView>)?.rootView = AnyView(EmptyView())
        window.contentView = nil
        window.close()
    }

    /// The mail's web view, once it is in the window.
    func mail() async throws -> WKWebView {
        func webView(in view: NSView) -> WKWebView? {
            (view as? WKWebView) ?? view.subviews.lazy.compactMap(webView).first
        }
        try await eventually { self.window.contentView.flatMap(webView) != nil }
        return try #require(window.contentView.flatMap(webView))
    }

    /// Saves the window's picture. WebKit draws a page in a process of its own, so a view drawn into an image has none of it:
    /// the page's own snapshot goes where it is.
    func capture(named name: String) async throws {
        let content = try #require(window.contentView), mail = try await mail()
        let page = try await mail.takeSnapshot(configuration: nil)
        let image = try #require(content.bitmapImageRepForCachingDisplay(in: content.bounds))
        content.cacheDisplay(in: content.bounds, to: image)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: image)
        var frame = mail.convert(mail.bounds, to: content)
        if content.isFlipped { frame.origin.y = content.bounds.height - frame.maxY }
        page.draw(in: frame)
        NSGraphicsContext.restoreGraphicsState()
        try keep(image, named: name)
    }
}
