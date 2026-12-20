import Foundation
import Network
import PillarStore
import PillarSync
import QuickLook
import SwiftUI
import Synchronization
import Testing
import UIKit
import WebKit
@testable import Pillar

/// The web view HTML mail renders in (`MailWebPage`): what it loads, what it runs, where its links go and how tall
/// it is. Fixture markup only, on example.com and a listener inside this process.
struct MailNavigationTests {
    private let mail = URL(string: "about:blank")!

    @Test func onlyTheMailsOwnDocumentLoads() {
        #expect(MailNavigation.decide(mail, type: .other, isMainFrame: true) == .load)
        // A frame, a refresh to the web, a form, a reload: none goes ahead.
        #expect(MailNavigation.decide(URL(string: "about:srcdoc")!, type: .other, isMainFrame: false) == .ignore)
        #expect(MailNavigation.decide(mail, type: .other, isMainFrame: false) == .ignore)
        let web = URL(string: "https://www.example.com/")!
        #expect(MailNavigation.decide(web, type: .other, isMainFrame: true) == .ignore)
        #expect(MailNavigation.decide(web, type: .formSubmitted, isMainFrame: true) == .ignore)
        #expect(MailNavigation.decide(mail, type: .reload, isMainFrame: true) == .ignore)
        #expect(MailNavigation.decide(nil, type: .other, isMainFrame: true) == .ignore)
    }

    @Test func aTappedWebLinkOpensInTheBrowser() {
        let https = URL(string: "https://www.example.com/fair")!
        let http = URL(string: "HTTP://www.example.com/")!
        #expect(MailNavigation.decide(https, type: .linkActivated, isMainFrame: true) == .openInBrowser(https))
        #expect(MailNavigation.decide(http, type: .linkActivated, isMainFrame: true) == .openInBrowser(http))
    }

    /// FR-26 for links, and compose doesn't exist yet: `javascript:`, `mailto:` and other links do nothing.
    @Test func otherTappedLinksDoNothing() {
        for link in ["javascript:document.title='x'", "mailto:ada@example.com", "tel:5550100", "about:blank",
                     "data:text/html,hi", "file:///etc/hosts"] {
            #expect(MailNavigation.decide(URL(string: link)!, type: .linkActivated, isMainFrame: true) == .ignore,
                    "\(link)")
        }
    }
}

struct MailHTMLTests {
    @Test func thePolicyComesBeforeTheMail() throws {
        let document = MailHTML.document("<p>Hi</p>")
        let policy = try #require(document.range(of: "Content-Security-Policy"))
        let mail = try #require(document.range(of: "<p>Hi</p>"))
        #expect(policy.lowerBound < mail.lowerBound)
        #expect(document.hasSuffix("<p>Hi</p>"))
    }

    @Test func aDoctypeStaysFirst() {
        let document = MailHTML.document("\n  <!DOCTYPE html><html><body>Hi</body></html>")
        #expect(document.hasPrefix("<!DOCTYPE html><meta http-equiv=\"Content-Security-Policy\""))
        #expect(document.hasSuffix("<html><body>Hi</body></html>"))
    }

    /// The mail's own viewport tags are taken out, so the app's `width=device-width` wins (decision 0060).
    @Test func theMailsOwnViewportIsTakenOut() {
        let tags = [
            #"<meta name="viewport" content="width=600">"#, #"<META NAME='Viewport' CONTENT='width=900'>"#,
            #"<meta content="width=600" name=viewport />"#, #"<meta content="a>b" name=" viewport ">"#,
        ]
        for tag in tags {
            #expect(MailHTML.withoutViewport("<head>\(tag)</head><p>Hi</p>") == "<head></head><p>Hi</p>", "\(tag)")
            let document = MailHTML.document("<head>\(tag)</head><p>Hi</p>")
            #expect(document.components(separatedBy: "name=\"viewport\"").count == 2, "\(document)")
        }
        let kept = #"<meta name="viewportish"><meta content="name=viewport" name="author"><p>viewport</p>"#
        #expect(MailHTML.withoutViewport(kept) == kept)
    }

    /// A crafted mail can't freeze the app on open: 128 KB of `<meta` with no `>` is stripped in linear time.
    @Test func craftedMetaTagsTakeLinearTime() {
        let crafted = String(repeating: "<meta a ", count: 16_000) + "viewport"
        let time = ContinuousClock().measure { #expect(MailHTML.document(crafted).hasSuffix(crafted)) }
        #expect(time < .milliseconds(500), "\(time)")
    }

    /// FR-25, FR-26: the one policy every mail gets. No script, frame, form or base URL, and nothing remote:
    /// images only from the mail's own parts and the app's scheme (decision 0069).
    @Test func thePolicyAllowsNoScriptAndNoRemoteImages() {
        #expect(MailHTML.contentSecurityPolicy == "default-src 'none'; style-src 'unsafe-inline'; "
            + "img-src data: cid: pillar-image:; font-src data:; media-src data:; form-action 'none'; base-uri 'none'")
    }

    /// FR-25: image requests send no referrer.
    @Test func theHeadSendsNoReferrer() throws {
        let document = MailHTML.document("<p>Hi</p>")
        let referrer = try #require(document.range(of: #"<meta name="referrer" content="no-referrer">"#))
        let mail = try #require(document.range(of: "<p>Hi</p>"))
        #expect(referrer.lowerBound < mail.lowerBound)
    }

    /// FR-25: the mail's markup goes to the web view as it is, images and all; WebKit's DOM is what the check reads.
    @Test func theMarkupIsLoadedAsItIs() {
        let mail = #"<img src="https://a.example.com/p.gif" width="1" height="1"><img src="https://a.example.com/r.png">"#
        #expect(MailHTML.document(mail).hasSuffix(mail))
    }

    /// FR-25: the rule list blocks every URL with an authority, images too, with no exception (decision 0069).
    @Test func theRulesBlockEveryURLWithAnAuthority() throws {
        let rules = try #require(try JSONSerialization.jsonObject(with: Data(MailHTML.rules.utf8)) as? [[String: Any]])
        #expect(rules.count == 1)
        #expect((rules[0]["trigger"] as? [String: Any])?["url-filter"] as? String == "^[a-z0-9+.-]+://")
        #expect((rules[0]["trigger"] as? [String: Any])?["resource-type"] == nil)
        #expect((rules[0]["action"] as? [String: Any])?["type"] as? String == "block")
    }
}

struct MailHeightTests {
    @Test func theHeightIsWholePointsAndCapped() {
        #expect(MailHeight.height(measured: 120.2) == 121)
        #expect(MailHeight.height(measured: 0) == 1)
        #expect(MailHeight.height(measured: -5) == 1)
        #expect(MailHeight.height(measured: .infinity) == 1)
        #expect(MailHeight.height(measured: 1_000_000) == MailHeight.maximum)
    }

    /// Setting the height changes the content size at the same width, which must not measure again: that is the
    /// loop a `100vh` mail grew without end in.
    @Test func onlyANewWidthMeasuresAgain() {
        #expect(!MailHeight.measuresAgain(measuredAt: nil, width: 390))
        #expect(!MailHeight.measuresAgain(measuredAt: 390, width: 390))
        #expect(!MailHeight.measuresAgain(measuredAt: 390, width: 390.2))
        #expect(MailHeight.measuresAgain(measuredAt: 200, width: 700))
        #expect(MailHeight.measuresAgain(measuredAt: 700, width: 200))
    }
}

/// FR-27 (odd mail 16): a mail wider than its view is zoomed out to fit it, never past `minimumZoom`.
struct MailWidthTests {
    @Test func aWideMailIsZoomedOutToFit() {
        #expect(abs(MailWidth.zoom(content: 900, viewport: 390, at: 1) - 390.0 / 900.0) < 1e-9)
        // Measured again after a zoom: the viewport is wider in CSS pixels, and the zoom is a share of the old one.
        #expect(abs(MailWidth.zoom(content: 1000, viewport: 900, at: 0.5) - 0.45) < 1e-9)
        #expect(MailWidth.zoom(content: 10_000, viewport: 390, at: 1) == MailWidth.minimumZoom)
    }

    @Test func aMailThatFitsKeepsItsZoom() {
        #expect(MailWidth.zoom(content: 390, viewport: 390, at: 1) == 1)
        #expect(MailWidth.zoom(content: 390.4, viewport: 390, at: 1) == 1)
        #expect(MailWidth.zoom(content: 200, viewport: 390, at: 0.5) == 0.5)
        #expect(MailWidth.zoom(content: .infinity, viewport: 390, at: 1) == 1)
        #expect(MailWidth.zoom(content: 900, viewport: 0, at: 1) == 1)
    }

    /// A viewport read mid-resize, still at the old width, is told apart from one that matches the view.
    @Test func aViewportFromBeforeAResizeDoesntMatch() {
        #expect(MailWidth.viewportMatches(390, at: 1, width: 390))
        #expect(MailWidth.viewportMatches(900, at: 390.0 / 900.0, width: 390))
        #expect(MailWidth.viewportMatches(391, at: 1, width: 390.5))
        #expect(!MailWidth.viewportMatches(200, at: 1, width: 700))
        #expect(!MailWidth.viewportMatches(.nan, at: 1, width: 700))
    }
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct MailWebPageTests {
    /// FR-26: a mail's script, inline handlers and `javascript:` link change nothing: no marker element, no new
    /// title, no changed text.
    @Test func scriptsInMailNeverRun() async throws {
        let html = """
            <html><head><title>Original</title></head>
            <body onload="document.title = 'Onload'">
            <p id="text">Plain words.</p>
            <script>
              document.title = 'Script';
              var marker = document.createElement('div'); marker.id = 'marker'; document.body.appendChild(marker);
              document.getElementById('text').textContent = 'Changed';
            </script>
            <img src="data:," onerror="document.title = 'Handler'">
            <a id="link" href="javascript:document.title = 'Link'">Tap</a>
            </body></html>
            """
        let host = try Host()
        defer { host.close() }
        let page = MailWebPage(open: { _ in Issue.record("A javascript: link opened") })
        host.show(page.webView)
        try await page.load(html)
        // The app's own probe runs in its own world, which content JavaScript being off doesn't stop.
        let probe = "[document.title, String(document.getElementById('marker') === null), "
            + "document.getElementById('text').textContent].join('|')"
        #expect(try await page.evaluate(probe) == "Original|true|Plain words.")

        try await page.evaluate("document.getElementById('link').click(); 'clicked'")
        try await Task.sleep(for: .milliseconds(500))
        #expect(try await page.evaluate(probe) == "Original|true|Plain words.")
        #expect(page.webView.title == "Original")
    }

    /// FR-25: nothing in a mail but an https image reaches the network. A listener in this process serves a
    /// pixel; a mail asks for it over http and https from a stylesheet `<link>`, CSS `@import`, a prefetch, a
    /// preload, an icon, a font, a frame, an audio element, a video and its poster, an object and a refresh, and
    /// over http from every kind of image, and the listener sees no connection. The same markup in a web view
    /// without the locks does reach it, so the listener can see the web view's requests.
    ///
    /// FR-27: the mail also shows an inline image by `cid:`, which loads from the app with remote content still
    /// blocked.
    @Test func remoteContentIsBlocked() async throws {
        let listener = try await PixelListener()
        defer { listener.stop() }
        let html = Self.remoteMail(port: listener.port, httpsImages: false)
        let mail = InlineFixture.html + html

        let host = try Host()
        defer { host.close() }
        let cache = FakeAttachmentCache(bytes: [InlineFixture.messageID: ["2": logoPNG]])
        let page = MailWebPage(
            open: { _ in },
            images: MailImages(messageID: InlineFixture.messageID, parts: InlineFixture.parts, cache: cache))
        host.show(page.webView)
        try await page.load(mail)
        try await Task.sleep(for: .seconds(2))
        #expect(listener.connections == 0, "The mail made \(listener.connections) connection(s)")
        #expect(try await page.logoSize() == "160x48", "The inline image didn't show")

        // The control: an ordinary web view, with JavaScript off too, does load the pixel.
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        let plain = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 400), configuration: configuration)
        host.show(plain)
        plain.loadHTMLString(html, baseURL: nil)
        #expect(await eventually { listener.connections > 0 }, "The control never reached the listener")
    }

    /// FR-25, FR-26, FR-27: an HTML or SVG attachment opened in Quick Look loads none of its remote content, and
    /// a script in it that would fetch from the listener makes no connection either.
    @Test(arguments: ["mail.html", "mail.svg"])
    func quickLookLoadsNoRemoteContent(name: String) async throws {
        let listener = try await PixelListener()
        defer { listener.stop() }
        let base = "http://127.0.0.1:\(listener.port)"
        let script = "<script>fetch('\(base)/script'); new Image().src = '\(base)/script.png'</script>"
        let body = name.hasSuffix(".svg")
            ? "<svg xmlns='http://www.w3.org/2000/svg'><image href='\(base)/svg.png' width='9' height='9'/>\(script)</svg>"
            : Self.remoteMail(port: listener.port, httpsImages: true) + script
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: name)
        try Data(body.utf8).write(to: file)

        let host = try Host()
        defer { host.close() }
        let preview = QLPreviewController(), source = QuickLookPreview.Coordinator(url: file)
        preview.dataSource = source
        host.window.rootViewController?.present(preview, animated: false)
        try await Task.sleep(for: .seconds(3))
        #expect(preview.currentPreviewItem != nil, "Quick Look didn't take the file")
        #expect(listener.connections == 0, "Quick Look made \(listener.connections) connection(s)")
    }

    /// FR-25, as Kyle changed it on 2026-12-20 (PILLAR-D55, B): a mail's remote images load over https when it
    /// opens, with no tap, from an `<img>`, `srcset`, `<picture>`, an inline style's `url()` and a table
    /// `background`, each at its own listener. Its likely tracking pixels make no request: one declared 1 by 1, a
    /// hidden one, and images at a tracker host (the test's list names the tracker listener's host, `localhost`),
    /// named by `<img>`, `srcset`, CSS `url()` and `background`, also with the host's trailing dot (`localhost.`) and in
    /// upper case. Nor does an `http` image.
    ///
    /// The listeners don't speak TLS, so a connection is the proof the web view asked: no test shows a remote
    /// image's pixels.
    @Test func httpsImagesLoadAndLikelyTrackingPixelsDont() async throws {
        let kinds = ["img", "srcset", "picture", "style", "background", "sheet", "media", "list", "svg", "input",
                     "imageSet"]
        var real: [String: PixelListener] = [:]
        for kind in kinds { real[kind] = try await PixelListener() }
        let pixel = try await PixelListener(), hidden = try await PixelListener()
        let tracker = try await PixelListener(), http = try await PixelListener()
        let all = Array(real.values) + [pixel, hidden, tracker, http]
        defer { all.forEach { $0.stop() } }
        func at(_ listener: PixelListener?, _ path: String, host: String = "127.0.0.1") -> String {
            "https://\(host):\(listener!.port)/\(path)"
        }
        let trackerURL = { (path: String) in at(tracker, path, host: "localhost") }
        let html = """
            <p id="t">Hello</p>
            <img src="\(at(real["img"], "real.png"))" width="120" height="40" alt="Real">
            <img srcset="\(at(real["srcset"], "srcset.png")) 1x">
            <picture><source srcset="\(at(real["picture"], "source.png"))"><img alt=""></picture>
            <div style="background-image: url('\(at(real["style"], "style.png"))'); height: 20px">Styled</div>
            <table background="\(at(real["background"], "table.png"))"><tr><td>Cell</td></tr></table>
            <style>.sheet { background: url(\(at(real["sheet"], "sheet.png"))) }
              @media screen { .media { background-image: url("\(at(real["media"], "media.png"))") } }
              ul { list-style-image: url('\(at(real["list"], "list.png"))') }
              .set { background-image: image-set("\(at(real["imageSet"], "set.png"))" 1x) }</style>
            <div class="sheet">Sheet</div><div class="media">Media</div><ul><li>Item</li></ul><div class="set">Set</div>
            <svg width="40" height="40"><image href="\(at(real["svg"], "svg.png"))" width="40" height="40"/></svg>
            <input type="image" src="\(at(real["input"], "go.png"))" width="80" height="30" alt="Go">
            <img src="\(at(pixel, "open.gif"))" width="1" height="1" alt="">
            <img src="\(at(hidden, "hidden.gif"))" style="display:none" width="300" height="100">
            <img src="\(trackerURL("t.png"))" width="600" height="200" alt="Banner">
            <img srcset="\(trackerURL("t2.png")) 2x">
            <div style="background: url(\(trackerURL("t3.png")))">Tracked</div>
            <table background="\(trackerURL("t4.png"))"><tr><td>Cell</td></tr></table>
            <div style="background: url(\(at(tracker, "t5.png", host: "localhost.")))">Dotted</div>
            <table background="\(at(tracker, "t6.png", host: "LOCALHOST."))"><tr><td>Dotted cell</td></tr></table>
            <img src="http://127.0.0.1:\(http.port)/plain.png" width="120" height="40">
            """
        let host = try Host()
        defer { host.close() }
        let page = MailWebPage(open: { _ in }, trackers: TrackerHosts(["localhost"]))
        host.show(page.webView)
        // The listeners never finish a TLS handshake, so the load isn't awaited; the images' connections are.
        let loading = Task { try await page.load(html) }
        #expect(await page.shows("Hello"), "The mail didn't show")
        for kind in kinds {
            #expect(await eventually { real[kind]!.connections > 0 }, "The \(kind) image made no connection")
        }
        try await Task.sleep(for: .seconds(2))
        #expect(pixel.connections == 0, "The 1 by 1 pixel made \(pixel.connections) connection(s)")
        #expect(hidden.connections == 0, "The hidden image made \(hidden.connections) connection(s)")
        #expect(tracker.connections == 0, "The tracker host's images made \(tracker.connections) connection(s)")
        #expect(http.connections == 0, "The http image made \(http.connections) connection(s)")
        all.forEach { $0.stop() }
        _ = await loading.result

        // The control: with no tracker list, the same mail does reach the tracker listener, so `localhost` is
        // reachable and the list is what kept it away.
        let control = try await PixelListener()
        defer { control.stop() }
        let unlisted = MailWebPage(open: { _ in }, trackers: TrackerHosts([]))
        host.show(unlisted.webView)
        let controlLoad = Task {
            try await unlisted.load("<img src='https://localhost:\(control.port)/t.png' width='600' height='200'>")
        }
        #expect(await eventually { control.connections > 0 }, "localhost was never reached")
        control.stop()
        _ = await controlLoad.result
    }

    /// FR-25, decision 0069: markup WebKit's tree builder misnests hides no pixel, since the check reads WebKit's
    /// own DOM. The 6 shapes of PR 125's review 6431561890 and the 2 spliced shapes of PR 122's reviews. Each runs
    /// twice: with a declared 1 by 1 pixel it sees no connection; with an ordinary 10 by 10 image in the same place
    /// it sees one wherever WebKit builds that image as an HTML `<img>`, which shows the shape is live.
    @Test(arguments: [
        "<form><svg></form><style>IMAGE</style>",
        "<table><svg><foreignObject><td></td></foreignObject><style><!--</style>IMAGE-->",
        "<table><tbody><svg><foreignObject><tr></tr></foreignObject><style><!--</style>IMAGE-->",
        "<p><b></p><svg></b><style><!--</style>IMAGE-->",
        "<b><b><b><b></b></b></b><div><svg></b><style>IMAGE</style>",
        "<svg></p><style>IMAGE</style>",
        "<title></titlex><script></title>IMAGE</script>",
        "<script><!--<script></script><style></script>IMAGE</style>",
    ])
    func misnestedPixelsMakeNoConnection(shape: String) async throws {
        let host = try Host()
        defer { host.close() }
        for size in [1, 10] {
            let listener = try await PixelListener()
            defer { listener.stop() }
            let image = "<img id=\"i\" src=\"https://127.0.0.1:\(listener.port)/i.gif\" width=\"\(size)\" height=\"\(size)\">"
            let page = MailWebPage(open: { _ in }, trackers: TrackerHosts([]))
            host.show(page.webView)
            try await page.load("<p id=\"t\">Hello</p>" + shape.replacingOccurrences(of: "IMAGE", with: image))
            let built = try await page.evaluate("""
                (() => { const i = document.getElementById('i');
                  return String(!!i && i.localName === 'img' && i.namespaceURI === 'http://www.w3.org/1999/xhtml'); })()
                """) == "true"
            if size == 1 {
                try await Task.sleep(for: .milliseconds(500))
                #expect(listener.connections == 0, "\(shape): the pixel made \(listener.connections) connection(s)")
            } else if built {
                #expect(await eventually { listener.connections > 0 }, "\(shape): the built image made no connection")
            } else {
                try await Task.sleep(for: .milliseconds(500))
                #expect(listener.connections == 0, "\(shape): an image WebKit didn't build made a connection")
            }
            page.webView.removeFromSuperview()
        }
    }

    /// FR-25, decision 0069: the design fails closed. With the check switched off, the mail with every image kind
    /// over https makes no connection: nothing in the web view itself reaches the network.
    @Test func withTheCheckOffNothingRemoteLoads() async throws {
        let listener = try await PixelListener()
        defer { listener.stop() }
        let host = try Host()
        defer { host.close() }
        let page = MailWebPage(open: { _ in }, trackers: TrackerHosts([]))
        page.checksRemoteImages = false
        host.show(page.webView)
        try await page.load("<p id='t'>Hello</p>" + Self.remoteMail(port: listener.port, httpsImages: true))
        #expect(await page.shows("Hello"))
        try await Task.sleep(for: .seconds(2))
        #expect(listener.connections == 0, "The mail made \(listener.connections) connection(s) with no check")
    }

    /// FR-25, decision 0069: a URL in the app's scheme that the mail writes itself loads nothing, whether it names
    /// an https URL, a made-up token, or a token the check issued in an earlier load.
    @Test func aMailsOwnSchemeURLsLoadNothing() async throws {
        let listener = try await PixelListener()
        defer { listener.stop() }
        let host = try Host()
        defer { host.close() }
        let page = MailWebPage(open: { _ in }, trackers: TrackerHosts([]))
        host.show(page.webView)
        try await page.load("<p id='t'>Hello</p><img id='r' src='https://127.0.0.1:\(listener.port)/r.png' "
            + "width='120' height='40'>")
        #expect(await eventually { listener.connections > 0 }, "The real image made no connection")
        let issued = try await page.evaluate("document.getElementById('r').getAttribute('src')")
        #expect(issued.hasPrefix("pillar-image:"), "\(issued)")
        try await Task.sleep(for: .milliseconds(500))
        let before = listener.connections
        let base = "https://127.0.0.1:\(listener.port)"
        let urls = [issued, "pillar-image:\(base)/a.png", "pillar-image:00000000000000000000000000000000",
                    "PILLAR-IMAGE:\(String(issued.dropFirst("pillar-image:".count)))", "pillar-image://127.0.0.1/b.png"]
        let mail = "<p id='t'>Again</p>" + urls.enumerated().map { index, url in
            "<img src='\(url)' width='120' height='40'><div style='background-image:url(\"\(url)\")'>\(index)</div>"
                + "<table background='\(url)'><tr><td>\(index)</td></tr></table>"
        }.joined()
        try await page.load(mail)
        #expect(await page.shows("Again"))
        try await Task.sleep(for: .seconds(1))
        #expect(listener.connections == before, "The mail's own scheme URLs made \(listener.connections - before)")
        #expect(try await page.evaluate("String(document.images[0].naturalWidth)") == "0")
    }

    /// FR-25: sizes and hiding are read as WebKit reads them. A width or height WebKit parses as 0 or 1 is a pixel
    /// whatever its text (`1/`, `1px;`, ` 1 `) or property (logical sizes too), and so is an image WebKit computes
    /// as hidden (`opacity:calc(0)` and `-1` included). An `<svg>` `<image>` sized by its own style or hidden by a
    /// presentation attribute is a pixel, and so is a `<picture>` whose `<source>` declares 1 by 1, since WebKit lays
    /// the `<img>` out at the source's size. An image whose own style or attribute hides it is a pixel inside a
    /// hidden parent too. The fixtures that just miss still load, an image in a hidden parent too, since only the
    /// image's own style counts.
    @Test func sizesAreReadAsWebKitReadsThem() async throws {
        let image = { (size: String) in "<img src=\"SRC\" \(size)>" }
        let svg = { (attributes: String) in "<svg width=\"40\" height=\"40\"><image href=\"SRC\" \(attributes)/></svg>" }
        let pixels = [
            #"width="1" height="1""#, #"width="1/" height="1/""#, #"width="1px;" height="1px;""#, #"width=" 1 ""#,
            #"height="0""#, #"width="0.5" height="1.0""#, #"style="width:1px;height:1px""#, #"style="max-width:1px""#,
            #"width="600" style="max-width:1px""#, #"style="WIDTH: 1PX; Height: 0""#, "hidden",
            #"width="300" height="100" style="display:none""#, #"width="300" height="100" style="visibility:hidden""#,
            #"width="300" height="100" style="opacity:0""#, #"width="300" height="100" style="opacity:0%""#,
            #"style="inline-size:1px;block-size:1px""#, #"width="300" height="100" style="opacity:calc(0)""#,
            #"width="300" height="100" style="opacity:-1""#,
        ].map(image) + [
            #"style="width:1px;height:1px""#, #"width="40" height="40" visibility="hidden""#,
            #"width="40" height="40" display="none""#, #"width="40" height="40" opacity="0""#,
            #"width="1" height="1""#,
        ].map(svg) + [
            #"<picture><source srcset="SRC" width="1" height="1"><img src="SRC" width="600" height="400"></picture>"#,
            #"<div style="visibility:hidden"><img src="SRC" width="300" height="100" style="visibility:hidden"></div>"#,
            #"<svg width="40" height="40" visibility="hidden"><image href="SRC" width="40" height="40" visibility="hidden"/></svg>"#,
        ]
        let misses = [
            #"width="2" height="2""#, #"width="600" height="1""#, #"width="1" height="600""#,
            #"width="100%" height="1%""#, #"width="300" height="100" style="opacity:0.5""#, "",
            #"style="width:1em;height:1em""#, #"width="abc" height="10""#,
        ].map(image) + [#"width="40" height="40""#, ""].map(svg) + [
            #"<picture><source srcset="SRC" width="600" height="400"><img width="600" height="400"></picture>"#,
            #"<div style="visibility:hidden"><img src="SRC" width="50" height="50"></div>"#,
        ]
        var listeners: [PixelListener] = []
        for _ in 0..<(pixels.count + misses.count) { listeners.append(try await PixelListener()) }
        defer { listeners.forEach { $0.stop() } }
        let html = "<p id='t'>Hello</p>" + (pixels + misses).enumerated().map { index, markup in
            markup.replacingOccurrences(of: "SRC", with: "https://127.0.0.1:\(listeners[index].port)/\(index).png")
        }.joined()
        let host = try Host()
        defer { host.close() }
        let page = MailWebPage(open: { _ in }, trackers: TrackerHosts([]))
        host.show(page.webView)
        try await page.load(html)
        for (index, size) in misses.enumerated() {
            let listener = listeners[pixels.count + index]
            #expect(await eventually { listener.connections > 0 }, "\(size) made no connection")
        }
        try await Task.sleep(for: .seconds(1))
        for (index, size) in pixels.enumerated() {
            #expect(listeners[index].connections == 0, "The pixel \(size) made \(listeners[index].connections)")
        }
    }

    /// FR-25: a mail can't steer the check. Elements named or id'd after what the script uses (`body`, `images`,
    /// `styleSheets`, `querySelectorAll`, `src`, `documentElement`, `getAttribute`) still have their pixel blocked
    /// and their real images loaded.
    @Test func aMailCantSteerTheCheck() async throws {
        let pixel = try await PixelListener(), image = try await PixelListener()
        let input = try await PixelListener(), styled = try await PixelListener()
        let all = [pixel, image, input, styled]
        defer { all.forEach { $0.stop() } }
        let at = { (listener: PixelListener, path: String) in "https://127.0.0.1:\(listener.port)/\(path)" }
        let html = """
            <p id="t">Hello</p>
            <form name="body"><input name="src"><input name="getAttribute"><input name="style"></form>
            <img name="images" id="querySelectorAll" src="data:,">
            <form id="documentElement" name="styleSheets"><input name="querySelectorAll"></form>
            <img name="body" id="src" src="\(at(pixel, "p.gif"))" width="1" height="1">
            <img name="querySelectorAll" id="styleSheets" src="\(at(image, "r.png"))" width="120" height="40">
            <form name="images"><input type="image" name="src" src="\(at(input, "go.png"))" width="80" height="30"></form>
            <form name="createElement" style="background-image:url('\(at(styled, "s.png"))')">
              <input name="style"><input name="hasAttribute">Styled</form>
            """
        let host = try Host()
        defer { host.close() }
        let page = MailWebPage(open: { _ in }, trackers: TrackerHosts([]))
        host.show(page.webView)
        try await page.load(html)
        for (listener, name) in [(image, "image"), (input, "input"), (styled, "form's style")] {
            #expect(await eventually { listener.connections > 0 }, "The \(name) made no connection")
        }
        try await Task.sleep(for: .seconds(1))
        #expect(pixel.connections == 0, "The pixel made \(pixel.connections) connection(s)")
    }

    /// FR-25, decision 0063: a blocked pixel shows nothing (no `src` left to break, empty alt text) and keeps its
    /// declared size; a tracker host's image too. The approved image is served through the app's fetcher, and
    /// shows at its natural size. The fetcher is asked only for the approved image.
    @Test func aBlockedPixelShowsNothingAndAnApprovedImageShows() async throws {
        let fetcher = ServedImages(logoPNG)
        let host = try Host()
        defer { host.close() }
        let page = MailWebPage(open: { _ in }, trackers: TrackerHosts(["tracker.example"]), fetcher: fetcher)
        host.show(page.webView)
        try await page.load("""
            <p id="t">Hello</p>
            <img id="p" src="https://www.example.com/open.gif" width="1" height="1" alt="Open">
            <img id="k" src="https://t.tracker.example/o.gif" width="600" height="200" alt="Banner">
            <img id="logo" src="https://www.example.com/logo.png" alt="Logo">
            """)
        #expect(try await page.evaluate("""
            ['p', 'k'].map((id) => { const i = document.getElementById(id);
              return [i.hasAttribute('src'), i.getAttribute('alt'), i.getAttribute('width')].join(); }).join('|')
            """) == "false,,1|false,,600")
        #expect(try await page.evaluate("String(document.getElementById('p').getBoundingClientRect().width)") == "1")
        #expect(try await page.evaluate(
            "(() => { const i = document.getElementById('logo'); return i.naturalWidth + 'x' + i.naturalHeight; })()")
            == "160x48")
        #expect(fetcher.asked == [URL(string: "https://www.example.com/logo.png")!])
    }

    /// FR-25: after the content process ends, the mail loads again and is checked again, with new tokens; the last
    /// load's tokens no longer work.
    @Test func aReloadIssuesNewTokens() async throws {
        let fetcher = ServedImages(logoPNG)
        let host = try Host()
        defer { host.close() }
        let page = MailWebPage(open: { _ in }, trackers: TrackerHosts([]), fetcher: fetcher)
        host.show(page.webView)
        try await page.load("<p id='t'>Hello</p><img id='logo' src='https://www.example.com/logo.png'>")
        let first = try await page.evaluate("document.getElementById('logo').getAttribute('src')")
        try page.endContentProcess()
        #expect(await page.shows("Hello"), "The mail stayed blank")
        #expect(await eventually { fetcher.asked.count == 2 }, "The reloaded mail's image wasn't fetched again")
        let second = try await page.evaluate("document.getElementById('logo').getAttribute('src')")
        #expect(first.hasPrefix("pillar-image:") && second.hasPrefix("pillar-image:") && first != second,
                "\(first), \(second)")
    }

    /// FR-25: the check is one pass over the elements and the style rules. A mail with 5,000 images of 1,000
    /// sizes and 5,000 style rules naming images loads within the suite's limit, with its images and rules pointed
    /// at the app's scheme.
    @Test func theCheckIsBoundedWork() async throws {
        let fetcher = ServedImages(logoPNG)
        let images = (0..<5_000).map { "<img src=\"https://www.example.com/i\($0 % 50).png\" width=\"\(10 + $0 % 1_000)\" height=\"20\">" }
        let rules = (0..<5_000).map { ".r\($0){background-image:url(https://www.example.com/c\($0).png)}" }
        let html = "<style>" + rules.joined() + "</style><p id='t' class='r7'>Hello</p>" + images.joined()
        let host = try Host()
        defer { host.close() }
        let page = MailWebPage(open: { _ in }, trackers: TrackerHosts([]), fetcher: fetcher)
        host.show(page.webView)
        let time = try await ContinuousClock().measure { try await page.load(html) }
        #expect(time < .seconds(30), "\(time)")
        #expect(try await page.evaluate("""
            [document.images[4999].getAttribute('src').startsWith('pillar-image:'),
             document.styleSheets[1].cssRules[4999].style.backgroundImage.includes('pillar-image:')].join()
            """) == "true,true")
        #expect(fetcher.asked.contains(URL(string: "https://www.example.com/c7.png")!))
    }

    /// FR-25, decision 0069: the limit on remote image fetches at once is the app's, not each page's. Three pages,
    /// as a thread shows them, each with 10 approved images, share the slots; while every fetch is held, no more
    /// than 6 run at once across them, and once they answer the rest are fetched in turn.
    @Test func fetchesAtOnceAreLimitedAcrossPages() async throws {
        let fetcher = HeldImages(logoPNG)
        let slots = RemoteImageFetchSlots(limit: 6)
        let host = try Host()
        defer { host.close() }
        var loads: [Task<Void, any Error>] = []
        for index in 0..<3 {
            let page = MailWebPage(open: { _ in }, trackers: TrackerHosts([]), fetcher: fetcher, fetchSlots: slots)
            host.show(page.webView)
            let html = "<p id='t'>Hello</p>" + (0..<10).map {
                "<img src='https://www.example.com/\(index)-\($0).png' width='20' height='20'>"
            }.joined()
            loads.append(Task { try await page.load(html) })
        }
        #expect(await eventually { fetcher.started == 6 }, "\(fetcher.started) fetches started")
        try await Task.sleep(for: .seconds(1))
        #expect(fetcher.started == 6 && fetcher.most == 6, "\(fetcher.started) started, \(fetcher.most) at once")
        fetcher.answer()
        for load in loads { try await load.value }
        #expect(fetcher.started == 30, "\(fetcher.started) of 30 images fetched")
        #expect(fetcher.most == 6, "\(fetcher.most) fetches at once")
    }

    /// FR-25: a mail shows before its remote images arrive. An image host that takes the connection and never
    /// answers holds up neither the mail's text nor its height.
    @Test func anImageHostThatNeverAnswersHoldsUpNothing() async throws {
        let silent = try await PixelListener(answers: false)
        defer { silent.stop() }
        let host = try Host()
        defer { host.close() }
        let page = MailWebPage(open: { _ in })
        let heights = Heights()
        page.onHeight = { heights.last = $0 }
        host.show(page.webView)
        let paragraphs = (1...30).map { "<p>Paragraph \($0) of a mail with a slow image.</p>" }.joined()
        let loading = Task {
            try await page.load("<p id='t'>Hello</p><img src='https://127.0.0.1:\(silent.port)/slow.png' "
                + "width='300' height='100'>" + paragraphs)
        }
        #expect(await eventually { silent.connections > 0 }, "The image was never asked for")
        #expect(await page.shows("Hello"), "The text waited for the image")
        #expect(await eventually { heights.last > 800 }, "The height waited for the image: \(heights.last)")
        #expect(page.webView.isLoading, "The image answered after all, so this tested nothing")
        silent.stop()
        _ = await loading.result
    }

    /// FR-25, FR-27: the fit to width (decision 0060) is worked out again once the mail's images have loaded, as
    /// after any load. The mail is shown at full size while its one image is held; the image, 900 pixels wide with
    /// its `max-width` lifted, then arrives and the page is zoomed out to fit it. A `cid:` image stands in for a
    /// remote one, whose listener can't answer over TLS: both end the same load, which is what measures again.
    @Test func theFitIsWorkedOutAgainOnceImagesLoad() async throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let wide = UIGraphicsImageRenderer(size: CGSize(width: 900, height: 60), format: format).pngData { context in
            UIColor.gray.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 900, height: 60))
        }
        let cache = CountingCache(remote: ["2": wide], network: .held)
        let host = try Host()
        defer { host.close() }
        let page = MailWebPage(
            open: { _ in },
            images: MailImages(messageID: InlineFixture.messageID, parts: InlineFixture.parts, cache: cache))
        let heights = Heights()
        page.onHeight = { height in
            heights.all.append(height)
            page.webView.frame.size.height = height
        }
        host.show(page.webView)
        let paragraphs = (1...10).map { "<p>Paragraph \($0) of a mail with a wide banner.</p>" }.joined()
        let loading = Task {
            try await page.load("<p id='t'>Hello</p><img src='cid:\(InlineFixture.contentID)' alt='' "
                + "style='max-width:none'>" + paragraphs)
        }
        #expect(await page.shows("Hello"), "The text waited for the image")
        #expect(await eventually { !heights.all.isEmpty }, "The mail was never measured")
        try await Task.sleep(for: .seconds(1))
        #expect(page.webView.pageZoom == 1, "Zoomed before the image arrived: \(page.webView.pageZoom)")
        await cache.release()
        _ = await loading.result
        let view = page.webView.bounds.width
        #expect(await eventually { abs(page.webView.pageZoom - view / 900) < 0.02 },
                "Zoom \(page.webView.pageZoom) after the image loaded, view \(view)")
    }

    /// FR-25: the web view keeps nothing between mails, and runs none of a mail's script.
    @Test func theWebViewKeepsNothingAndRunsNoScript() {
        let page = MailWebPage(open: { _ in })
        let configuration = page.webView.configuration
        #expect(!configuration.websiteDataStore.isPersistent)
        #expect(!configuration.defaultWebpagePreferences.allowsContentJavaScript)
        #expect(!configuration.preferences.javaScriptCanOpenWindowsAutomatically)
    }

    /// The web view is as tall as the mail and never scrolls inside, so the thread's scroll view scrolls it.
    @Test func theWebViewIsAsTallAsTheMail() async throws {
        let host = try Host()
        defer { host.close() }
        let page = MailWebPage(open: { _ in })
        let heights = Heights()
        page.onHeight = { heights.last = $0 }
        host.show(page.webView)
        let paragraphs = (1...40).map { "<p>Paragraph \($0) of a long mail.</p>" }.joined()
        try await page.load(paragraphs)
        #expect(await eventually { heights.last > 1000 }, "Height: \(heights.last)")
        #expect(!page.webView.scrollView.isScrollEnabled)
        let scrollHeight = try await page.evaluate("String(document.documentElement.scrollHeight)")
        #expect(Double(scrollHeight).map { abs($0 - heights.last) < 2 } == true,
                "Page \(scrollHeight), view \(heights.last)")
    }

    /// A mail laid out by the view's height doesn't grow without end when the height is fed back into the view's
    /// frame, as `MailWebView` does: a `100vh` element, and a `height="100%"` table in a mail with no doctype.
    @Test(arguments: [
        #"<div style="height:100vh">A</div><p>B</p>"#,
        #"<table width="100%" height="100%"><tr><td>A</td></tr></table><p>B</p>"#,
    ])
    func aMailLaidOutByTheViewsHeightSettles(html: String) async throws {
        let host = try Host()
        defer { host.close() }
        let page = MailWebPage(open: { _ in })
        let heights = Heights()
        page.onHeight = { height in
            heights.all.append(height)
            page.webView.frame.size.height = height
        }
        host.show(page.webView)
        try await page.load(html)
        #expect(await eventually { !heights.all.isEmpty })
        try await Task.sleep(for: .seconds(2))
        let settled = heights.all.count
        try await Task.sleep(for: .seconds(2))
        #expect(heights.all.count == settled, "Still changing: \(heights.all)")
        #expect(heights.all.count <= 3, "Heights: \(heights.all)")
        #expect(heights.last < 500, "Heights: \(heights.all)")
    }

    /// A view that gets wider gets shorter: the mail's lines wrap less, and the height follows them down.
    @Test func theHeightShrinksWhenTheViewGetsWider() async throws {
        let host = try Host()
        defer { host.close() }
        let page = MailWebPage(open: { _ in })
        let heights = Heights()
        page.onHeight = { height in
            heights.all.append(height)
            page.webView.frame.size.height = height
        }
        host.show(page.webView)
        page.webView.frame.size.width = 200
        let paragraphs = (1...20).map { "<p>Paragraph \($0) of a mail that wraps on a narrow view.</p>" }.joined()
        try await page.load(paragraphs)
        #expect(await eventually { heights.last > 0 })
        try await Task.sleep(for: .seconds(1))
        let narrow = heights.last

        page.webView.frame.size.width = 700
        #expect(await eventually { heights.last < narrow * 0.75 }, "Narrow \(narrow), wide \(heights.last)")
        try await Task.sleep(for: .seconds(1))
        let content = try await page.evaluate("String(\(MailHeight.script))")
        #expect(Double(content).map { abs($0 - heights.last) < 2 } == true,
                "Content \(content), view \(heights.last)")
    }

    /// A mail that fits a narrow view still fits once the view gets wider: it stays at full size, and its height is
    /// its content's, even when WebKit lays the content out at the new width before its viewport catches up.
    @Test func aMailThatFitsStaysAtFullSizeWhenTheViewGetsWider() async throws {
        let host = try Host()
        defer { host.close() }
        let page = MailWebPage(open: { _ in })
        let heights = Heights()
        page.onHeight = { height in
            heights.all.append(height)
            page.webView.frame.size.height = height
        }
        host.show(page.webView)
        page.webView.frame.size.width = 200
        let paragraphs = (1...20).map { "<p>Paragraph \($0) of a mail that fits any width.</p>" }.joined()
        try await page.load(paragraphs)
        #expect(await eventually { heights.last > 0 })
        try await Task.sleep(for: .seconds(1))
        #expect(page.webView.pageZoom == 1)
        let narrow = heights.last

        page.webView.frame.size.width = 700
        #expect(await eventually { heights.last < narrow * 0.75 }, "Narrow \(narrow), wide \(heights.last)")
        try await Task.sleep(for: .seconds(1))
        #expect(page.webView.pageZoom == 1, "Zoom \(page.webView.pageZoom)")
        let content = try await page.evaluate("String(\(MailHeight.script))")
        #expect(Double(content).map { abs($0 - heights.last) < 2 } == true,
                "Content \(content), view \(heights.last)")
        #expect(try await page.evaluate("String(window.innerWidth)") == "700")
    }

    /// FR-27: a mail that sets its own fixed-width viewport is still fitted to the view, and is measured only a few
    /// times. The app's viewport wins over the mail's (decision 0060), so the layout viewport is the view's width.
    @Test(arguments: [
        ("width=600", true), ("width=900", true), ("width=600", false), ("width=320, initial-scale=2", false),
    ])
    func aMailWithItsOwnViewportFitsAndSettles(viewport: String, wide: Bool) async throws {
        let host = try Host()
        defer { host.close() }
        let page = MailWebPage(open: { _ in })
        let heights = Heights()
        page.onHeight = { height in
            heights.all.append(height)
            page.webView.frame.size.height = height
        }
        host.show(page.webView)
        let paragraphs = (1...10).map { "<p>Paragraph \($0) of a newsletter.</p>" }.joined()
        let table = #"<table width="900"><tr><td>A</td><td align="right">Last column</td></tr></table>"#
        let html = #"<html><head><meta name="viewport" content="\#(viewport)"></head><body>"#
            + (wide ? table : "") + paragraphs + "</body></html>"
        try await page.load(html)
        #expect(await eventually { !heights.all.isEmpty })
        try await Task.sleep(for: .seconds(2))
        let settled = heights.all.count
        try await Task.sleep(for: .seconds(2))
        #expect(heights.all.count == settled, "Still measuring: \(heights.all.count) heights")
        #expect(heights.all.count <= 4, "Heights: \(heights.all.count)")
        let view = page.webView.bounds.width
        let zoom = page.webView.pageZoom
        #expect(abs(zoom - (wide ? view / 900 : 1)) < 0.02, "Zoom \(zoom)")
        let innerWidth = try #require(Double(try await page.evaluate("String(window.innerWidth)")))
        #expect(abs(CGFloat(innerWidth) * zoom - view) < 1, "Viewport \(innerWidth) at zoom \(zoom)")
        let scrollWidth = try #require(Double(try await page.evaluate(
            "String(document.documentElement.scrollWidth)")))
        #expect(CGFloat(scrollWidth) * zoom <= view + 1, "Content \(scrollWidth) at zoom \(zoom), view \(view)")
    }

    /// The mail can't steer the app's script or hide from it: an `id` or `name` that names what the script uses
    /// (one such element, two, a `document.body`, a form's field), a scrolling wrapper as tall as the view, and a
    /// body laid out bottom to top. Each is as tall as its 20 paragraphs, and no element of the mail is restyled.
    @Test(arguments: [
        "<p id='pillarEnd'>Account 12345.</p>%@",
        "<p id='pillarEnd'>a</p><p id='pillarEnd'>b</p>%@",
        "<img name='body' src='data:,'><img name='createElement' src='data:,'>%@",
        "<form><input name='scrollHeight'><input name='getBoundingClientRect'></form>%@",
        "<!DOCTYPE html><style>html,body{height:100%}.w{height:100%;overflow:auto}</style><div class=w>%@</div>",
        "<style>body{display:flex;flex-direction:column-reverse}</style>%@",
    ])
    func aMailCantHideFromTheHeight(html: String) async throws {
        let host = try Host()
        defer { host.close() }
        let page = MailWebPage(open: { _ in })
        let heights = Heights()
        page.onHeight = { heights.last = $0 }
        host.show(page.webView)
        let paragraphs = (1...20).map { "<p>Paragraph \($0) of a mail.</p>" }.joined()
        try await page.load(html.replacingOccurrences(of: "%@", with: paragraphs))
        #expect(await eventually { heights.last > 600 }, "Height: \(heights.last)")
        #expect(try await page.evaluate("String(document.querySelector('[style]'))") == "null")
    }

    /// When WebKit's content process ends, as iOS does under memory pressure, the mail loads again rather than
    /// staying blank, with remote content still blocked (FR-25).
    @Test func theMailLoadsAgainWhenTheContentProcessEnds() async throws {
        let listener = try await PixelListener()
        defer { listener.stop() }
        let host = try Host()
        defer { host.close() }
        let page = MailWebPage(open: { _ in })
        host.show(page.webView)
        try await page.load("<p id='t'>Hello</p><img src='http://127.0.0.1:\(listener.port)/pixel.png'>")
        #expect(try await page.evaluate(Self.text) == "Hello")

        try page.endContentProcess()
        #expect(await page.shows("Hello"), "The mail stayed blank")
        try await Task.sleep(for: .seconds(1))
        #expect(listener.connections == 0, "The reloaded mail made \(listener.connections) connection(s)")
    }

    /// A mail that ends the content process after every finished load is loaded again three times, then left.
    ///
    /// Every step waits on what the page reports, not on time: each end of the process is the page's own
    /// `onContentProcessEnd`, saying whether it loads again, and each reload is read back before the next kill, so
    /// every kill ends a process that has the mail loaded.
    @Test func aMailThatKeepsEndingTheProcessStopsLoadingAgain() async throws {
        let host = try Host()
        defer { host.close() }
        let page = MailWebPage(open: { _ in })
        let (ends, ended) = AsyncStream<Bool>.makeStream()
        page.onContentProcessEnd = { ended.yield($0) }
        let (giveUps, gaveUp) = AsyncStream<Void>.makeStream()
        let reported = Counter()
        page.onGiveUp = { reported.count += 1; gaveUp.yield() }
        var nextGiveUp = giveUps.makeAsyncIterator()
        var nextEnd = ends.makeAsyncIterator()
        host.show(page.webView)
        try await page.load("<p id='t'>Hello</p>")
        for time in 1...3 {
            try page.endContentProcess()
            #expect(await nextEnd.next() == true, "Reload \(time) wasn't started")
            #expect(await page.shows("Hello"), "Reload \(time) didn't show the mail")
            #expect(reported.count == 0, "A give-up was reported after end \(time)")
        }
        try page.endContentProcess()
        #expect(await nextEnd.next() == false, "A fourth reload was started")
        // The give-up is reported to the view, once, after the fourth end and not before.
        #expect(await nextGiveUp.next() != nil, "The give-up wasn't reported")
        #expect(reported.count == 1, "The give-up was reported \(reported.count) times")
        // Past the cap the page loads nothing: no navigation is under way, and the mail never comes back.
        #expect(!page.webView.isLoading)
        #expect(await !page.shows("Hello", tries: 20), "The mail loaded again after the cap")
    }

    /// FR-27: once the reload cap is reached, the thread shows the mail's text, not a blank web view.
    @Test func aMailThatKeepsEndingTheProcessShowsAsText() async throws {
        let host = try Host()
        defer { host.close() }
        let html = "<p id='t'>Hello</p><p>Second line</p>"
        let shownText = Counter()
        var view = MailWebView(html: html, accessibilityID: "mail-body")
        view.onFallbackShown = { shownText.texts.append($0) }
        let controller = UIHostingController(rootView: view)
        host.show(controller.view)
        controller.view.frame.size = CGSize(width: 390, height: 600)
        let webView = try #require(await Self.webView(in: controller.view))
        for time in 1...3 {
            #expect(await webView.shows("Hello"), "Reload \(time) didn't show the mail")
            let old = webView.processID
            try webView.endContentProcess()
            #expect(await eventually { webView.processID != old && webView.processID > 0 }, "No reload \(time)")
        }
        #expect(await webView.shows("Hello"), "The last reload didn't show the mail")
        try webView.endContentProcess()
        #expect(await eventually { Self.webViewIfAny(in: controller.view) == nil }, "The web view stayed")
        // The view is in its fallback state: it showed `MessageText`'s text of the mail, once.
        #expect(await eventually { !shownText.texts.isEmpty }, "The fallback never appeared")
        #expect(shownText.texts == [HTMLText.plainText(fromHTML: html)], "The fallback showed \(shownText.texts)")
        #expect(shownText.texts.first?.contains("Hello") == true && shownText.texts.first?.contains("Second line") == true)
    }

    /// Reopening the thread loads the mail again with a fresh count: a page that used up its reloads loads and
    /// reloads again after `load(_:)`, where the old count would have stopped it.
    @Test func reopeningTheThreadResetsTheReloadCount() async throws {
        let host = try Host()
        defer { host.close() }
        let page = MailWebPage(open: { _ in })
        let (ends, ended) = AsyncStream<Bool>.makeStream()
        page.onContentProcessEnd = { ended.yield($0) }
        var nextEnd = ends.makeAsyncIterator()
        host.show(page.webView)
        try await page.load("<p id='t'>Hello</p>")
        for _ in 1...3 {
            try page.endContentProcess()
            #expect(await nextEnd.next() == true)
            #expect(await page.shows("Hello"))
        }
        try page.endContentProcess()
        #expect(await nextEnd.next() == false)

        try await page.load("<p id='t'>Hello again</p>")
        try page.endContentProcess()
        #expect(await nextEnd.next() == true, "The count wasn't reset")
        #expect(await page.shows("Hello again"), "The mail didn't come back after the reset")
    }

    @MainActor private static func webViewIfAny(in view: UIView) -> WKWebView? {
        if let web = view as? WKWebView { return web }
        for sub in view.subviews { if let found = webViewIfAny(in: sub) { return found } }
        return nil
    }

    @MainActor private static func webView(in view: UIView) async throws -> WKWebView? {
        _ = await eventually { webViewIfAny(in: view) != nil }
        return webViewIfAny(in: view)
    }

    fileprivate static let text = "String(document.getElementById('t') && document.getElementById('t').textContent)"

    /// Every way a mail can name a remote resource, each over http and https, at the listener. The image kinds are
    /// over http only unless `httpsImages`, since a mail's https images now load (FR-25, decision 0063).
    private static func remoteMail(port: UInt16, httpsImages: Bool) -> String {
        ["http", "https"].map { scheme in
            let base = "\(scheme)://127.0.0.1:\(port)"
            let images = scheme == "http" || httpsImages ? """
                <style>.bg\(scheme) { background-image: url("\(base)/background.png"); }</style>
                <div class="bg\(scheme)">Remote pixel ahead.</div>
                <img src="\(base)/image.png" width="40" height="30">
                <img srcset="\(base)/srcset.png 2x">
                <picture><source srcset="\(base)/source.png"><img alt=""></picture>
                <table background="\(base)/table.png"><tr><td>Cell</td></tr></table>
                """ : ""
            return """
                <link rel="stylesheet" href="\(base)/style.css">
                <link rel="prefetch" href="\(base)/prefetch.png">
                <link rel="preload" as="image" href="\(base)/preload.png">
                <link rel="icon" href="\(base)/icon.png">
                <meta http-equiv="refresh" content="0; url=\(base)/refresh">
                <style>
                  @import url("\(base)/import.css");
                  @font-face { font-family: Remote\(scheme); src: url("\(base)/font.woff"); }
                  .font\(scheme) { font-family: Remote\(scheme); }
                </style>
                <p class="font\(scheme)">Remote font ahead.</p>
                <img src="\(base)/pixel.png" width="1" height="1">
                \(images)
                <iframe src="\(base)/frame.html"></iframe>
                <audio src="\(base)/audio.mp3" autoplay></audio>
                <video poster="\(base)/poster.png"><source src="\(base)/video.mp4"></video>
                <object data="\(base)/object.svg"></object>
                <form action="\(base)/form"><input name="q" value="x"></form>
                """
        }.joined()
    }
}

@MainActor
private final class Heights {
    var all: [CGFloat] = []
    var last: CGFloat {
        get { all.last ?? 0 }
        set { all.append(newValue) }
    }
}

@MainActor
private final class Counter {
    var count = 0
    var texts: [String] = []
}

/// A window of its own in the test host's scene, as wide as a phone, for web views to load in.
@MainActor
private final class Host {
    let window: UIWindow

    init() throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        window.isHidden = false
    }

    func show(_ view: UIView) {
        view.frame = CGRect(x: 0, y: 0, width: 390, height: max(view.frame.height, 1))
        window.rootViewController?.view.addSubview(view)
    }

    func close() {
        window.isHidden = true
        window.rootViewController = nil
    }
}

/// A TCP listener on the loopback that counts connections and answers each with a 1-pixel GIF over HTTP. A TLS
/// connection counts too: its handshake fails, but only after the connection is made.
private final class PixelListener: Sendable {
    let port: UInt16
    private let listener: NWListener
    private let count = Counter()

    var connections: Int { count.value.withLock { $0 } }

    private final class Counter: Sendable {
        let value = Mutex(0)
    }

    /// `answers`: whether each connection is answered with the pixel, or taken and left waiting for ever.
    init(answers: Bool = true) async throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        self.listener = listener
        let count = self.count, waiting = self.waiting
        listener.newConnectionHandler = { connection in
            count.value.withLock { $0 += 1 }
            connection.start(queue: .global())
            guard answers else {
                waiting.value.withLock { $0.append(connection) }
                return
            }
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { _, _, _, _ in
                let gif = Data(base64Encoded: "R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7")!
                let head = "HTTP/1.1 200 OK\r\nContent-Type: image/gif\r\nContent-Length: \(gif.count)\r\n"
                    + "Connection: close\r\n\r\n"
                connection.send(content: Data(head.utf8) + gif, completion: .contentProcessed { _ in
                    connection.cancel()
                })
            }
        }
        let ready = AsyncStream<NWListener.State>.makeStream()
        listener.stateUpdateHandler = { ready.continuation.yield($0) }
        listener.start(queue: .global())
        for await state in ready.stream {
            if case .ready = state { break }
            if case .failed(let error) = state { throw error }
        }
        listener.stateUpdateHandler = nil
        port = try #require(listener.port?.rawValue)
    }

    func stop() {
        listener.cancel()
        waiting.value.withLock { open in
            open.forEach { $0.cancel() }
            open.removeAll()
        }
    }

    /// Connections left waiting, to end when the listener stops.
    private let waiting = Waiting()

    private final class Waiting: Sendable {
        let value = Mutex<[NWConnection]>([])
    }
}

/// Serves the same image for every approved URL, in place of the network, and keeps the URLs it was asked for.
private final class ServedImages: RemoteImageFetching {
    private let bytes: Data
    private let log = Mutex<[URL]>([])

    init(_ bytes: Data) {
        self.bytes = bytes
    }

    var asked: [URL] { log.withLock { $0 } }

    func image(at url: URL, trackers: TrackerHosts) async throws -> (data: Data, mimeType: String) {
        log.withLock { $0.append(url) }
        return (bytes, "image/png")
    }
}

/// Holds every fetch until `answer()`, then serves the same image for each, and counts how many ran at once.
private final class HeldImages: RemoteImageFetching {
    private let bytes: Data
    private let state = Mutex<(started: Int, open: Int, most: Int, answered: Bool,
                               waiting: [CheckedContinuation<Void, Never>])>((0, 0, 0, false, []))

    init(_ bytes: Data) {
        self.bytes = bytes
    }

    var started: Int { state.withLock { $0.started } }
    var most: Int { state.withLock { $0.most } }

    /// Lets every held fetch, and every later one, answer.
    func answer() {
        let waiting = state.withLock { state in
            state.answered = true
            defer { state.waiting = [] }
            return state.waiting
        }
        waiting.forEach { $0.resume() }
    }

    func image(at url: URL, trackers: TrackerHosts) async throws -> (data: Data, mimeType: String) {
        await withCheckedContinuation { (wait: CheckedContinuation<Void, Never>) in
            let answered = state.withLock { state in
                state.started += 1
                state.open += 1
                state.most = max(state.most, state.open)
                if !state.answered { state.waiting.append(wait) }
                return state.answered
            }
            if answered { wait.resume() }
        }
        state.withLock { $0.open -= 1 }
        return (bytes, "image/png")
    }
}

extension WKWebView {
    fileprivate var processID: pid_t { value(forKey: "_webProcessIdentifier") as? pid_t ?? 0 }

    /// Ends WebKit's content process for this page, as iOS does under memory pressure: SIGKILL to the process by
    /// its ID. WebKit's own `_killWebContentProcess` asks ExtensionKit to end it, which on the simulator sometimes
    /// fails ("Failed to terminate process") and leaves the process running, so a test could read the old page.
    fileprivate func endContentProcess() throws {
        let pid = processID
        try #require(pid > 0, "The page has no content process")
        try #require(kill(pid, SIGKILL) == 0, "kill: \(String(cString: strerror(errno)))")
    }

    /// Whether the fixture's `t` paragraph reads `text` within `tries` tenths of a second.
    fileprivate func shows(_ text: String, tries: Int = 100) async -> Bool {
        for _ in 0..<tries {
            let value = try? await evaluateJavaScript(MailWebPageTests.text, in: nil, contentWorld: .defaultClient)
            if value as? String == text { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return false
    }
}

extension MailWebPage {
    /// Runs the app's own JavaScript in its own world and returns the result as text.
    @discardableResult
    fileprivate func evaluate(_ script: String) async throws -> String {
        let value = try await webView.evaluateJavaScript(script, in: nil, contentWorld: .defaultClient)
        return value as? String ?? String(describing: value)
    }

    fileprivate func endContentProcess() throws { try webView.endContentProcess() }

    fileprivate func shows(_ text: String, tries: Int = 100) async -> Bool {
        await webView.shows(text, tries: tries)
    }
}

/// Whether `condition` holds within about 10 seconds, checked every tenth of a second.
@MainActor
private func eventually(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<100 {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(100))
    }
    return condition()
}
