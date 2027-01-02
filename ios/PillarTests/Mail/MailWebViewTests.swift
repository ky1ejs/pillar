import Foundation
import MailFeature
import Network
import PillarStore
import PillarSync
import SwiftUI
import Synchronization
import Testing
import WebKit
// The iPhone's hosted tests build this file, and so does PillarMacMailTests, a macOS test bundle that runs these suites
// with no simulator (PILLAR-379, docs/ci-speed.md section 6). Each test only the iPhone can run is in `#if os(iOS)`.
#if os(macOS)
import AppKit
#else
import QuickLook
import UIKit
@testable import Pillar
#endif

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

    /// FR-27: a doctype behind what HTML's parser lets stand before one (a byte order mark, whitespace, comments,
    /// `<?xml?>`) still comes before the app's head, so the mail stays in standards mode (decision 0068).
    @Test func aDoctypeBehindCommentsStaysAheadOfTheHead() {
        let mail = "<html><body>Hi</body></html>"
        let cases = [
            ("\u{FEFF}<!DOCTYPE html>", "<!DOCTYPE html>"),
            ("<!-- template 3 -->\n<!doctype html>", "<!-- template 3 -->\n<!doctype html>"),
            (" \r\n<!-- a -- b --->\t<!---->\n<!DOCTYPE html>", "<!-- a -- b --->\t<!---->\n<!DOCTYPE html>"),
            (#"<?xml version="1.0"?><!DOCTYPE html PUBLIC "-//W3C//DTD XHTML 1.0 Strict//EN">"#,
             #"<?xml version="1.0"?><!DOCTYPE html PUBLIC "-//W3C//DTD XHTML 1.0 Strict//EN">"#),
        ]
        for (prolog, kept) in cases {
            let document = MailHTML.document(prolog + mail)
            #expect(document.hasPrefix(kept + #"<meta http-equiv="Content-Security-Policy""#), "\(document)")
            #expect(document.hasSuffix(mail))
        }
    }

    /// FR-25: the head goes ahead of the mail's markup wherever the parser would read markup before the doctype:
    /// after a comment that ends early (`<!-->`, `<!--->`, `--!>`), text, a tag, or a comment with no end.
    @Test func markupBeforeADoctypeNeverComesAheadOfThePolicy() {
        for mail in ["<!--><img src=x><!-- --><!DOCTYPE html>", "<!---><p>Hi</p>--><!DOCTYPE html>",
                     "<!-- a --!><p>Hi</p>--><!DOCTYPE html>", "Hi<!DOCTYPE html>", "<p>Hi</p><!DOCTYPE html>",
                     "\u{A0}<!DOCTYPE html>", "<!-- open <!DOCTYPE html", "<!-- a > b --><!DOCTYPE html>"] {
            let document = MailHTML.document(mail)
            #expect(document.hasPrefix(#"<meta http-equiv="Content-Security-Policy""#), "\(mail)")
            #expect(document.hasSuffix(mail), "\(mail)")
        }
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

    #if os(iOS)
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
    #endif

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
        let unlisted = try await Self.page(.noTrackers)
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
            let page = try await Self.page(.noTrackers)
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
        let page = try await Self.page(.noTrackers)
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
        let page = try await Self.page(.noTrackers)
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
        let page = try await Self.page(.noTrackers)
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
        let page = try await Self.page(.noTrackers)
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

    /// FR-25: re-opening a page reads the image from disk, even when the fetcher is offline.
    @Test func remoteImagesAreCachedAcrossPages() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "RemoteImages-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        let fetcher = ServedImages(logoPNG)
        let host = try Host()
        defer { host.close() }
        let html = """
            <img id="pixel" src="https://www.example.com/open.gif" width="1" height="1">
            <img id="logo" src="https://www.example.com/logo.png">
            """
        let url = URL(string: "https://www.example.com/logo.png")!
        let pixel = URL(string: "https://www.example.com/open.gif")!
        let cache = RemoteImageCache(folder: folder)
        let first = MailWebPage(open: { _ in }, trackers: TrackerHosts([]), fetcher: fetcher, remoteImageCache: cache)
        host.show(first.webView)
        try await first.load(html)
        #expect(fetcher.asked == [url])
        #expect(await cache.image(at: pixel, generation: cache.generation) == nil)
        let offline = ServedImages(logoPNG, offline: true)
        // Open a new cache instance too, proving that the bytes really are on disk.
        let restarted = RemoteImageCache(folder: folder)
        let second = MailWebPage(open: { _ in }, trackers: TrackerHosts([]), fetcher: offline,
                                 remoteImageCache: restarted)
        host.show(second.webView)
        try await second.load(html)
        #expect(offline.asked.isEmpty)
        #expect(try await second.evaluate("""
            (() => { const i = document.getElementById('logo'); const box = i.getBoundingClientRect();
              return box.width + 'x' + box.height; })()
            """) == "160x48")
    }

    @Test(arguments: [false, true])
    func aCachedWidthOnlyImageReservesItsBoxWhileAnUncachedImageIsStillLoading(stylesheet: Bool) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "RemoteImages-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = RemoteImageCache(folder: folder)
        let logo = URL(string: "https://www.example.com/logo.png")!
        let silent = try await PixelListener(answers: false)
        defer { silent.stop() }
        let host = try Host()
        defer { host.close() }

        // First open fills the cache through the same path as the app.
        let first = MailWebPage(open: { _ in }, trackers: TrackerHosts([]), fetcher: ServedImages(logoPNG),
                                remoteImageCache: cache)
        host.show(first.webView)
        let sizing = stylesheet ? "class='banner'" : "width='320' style='height:auto'"
        let banner = """
            <style>.banner { width: 320px; height: auto }</style>
            <img id="logo" src="\(logo.absoluteString)" \(sizing)>
            <p id="t">Next comes the text</p>
            """
        try await first.load(banner)
        first.webView.removeFromSuperview()

        // Relaunch with only the persisted bytes and an empty in-memory index.
        let restarted = RemoteImageCache(folder: folder)
        let page = MailWebPage(open: { _ in }, remoteImageCache: restarted)
        let heights = Heights()
        page.onHeight = { heights.last = $0 }
        host.show(page.webView)
        let loading = Task {
            try await page.load(banner + "<img src='https://127.0.0.1:\(silent.port)/slow.png'>")
        }
        defer { loading.cancel() }
        #expect(await eventually { silent.connections > 0 })
        try #require(await eventually { !heights.all.isEmpty })
        #expect((heights.all.first ?? 0) > 96)
        #expect(page.webView.isLoading)
        #expect(await page.shows("Next comes the text"))
        #expect(try await page.evaluate("document.getElementById('logo').style.aspectRatio") == "auto 160 / 48")
        #expect(try await page.evaluate("""
            String(document.getElementById('logo').getBoundingClientRect().height)
            """) == "96")
        silent.stop()
        _ = await loading.result

        let previousGeneration = restarted.generation
        try await restarted.removeAllFiles()
        #expect(await restarted.knownDimensions(for: [logo], generation: previousGeneration)[logo] == nil)
        #expect(await restarted.knownDimensions(for: [logo], generation: restarted.generation)[logo] == nil)
    }

    /// FR-25: the scheme task receives bytes before EOF, and only a complete response reaches disk.
    @Test(arguments: [200, 206, 204, 226])
    func remoteImageChunksReachTheSchemeBeforeCaching(status: Int) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "RemoteImages-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = RemoteImageCache(folder: folder)
        let url = URL(string: "https://www.example.com/logo.png")!
        let webView = WKWebView()
        let complete = Data([1, 2, 3, 4, 5, 6])
        let first = Data(complete.prefix(3))
        let cases = status == 200 ? [true, false] : [false]
        for shouldComplete in cases {
            var headers = ["Content-Type": "image/png", "Content-Length": status == 200 ? "6" : "3"]
            if status == 206 { headers["Content-Range"] = "bytes 0-2/6" }
            let response = try #require(HTTPURLResponse(url: url, statusCode: status,
                                                         httpVersion: "HTTP/1.1", headerFields: headers))
            let (body, sender) = AsyncThrowingStream<Data, any Error>.makeStream()
            defer { sender.finish() }
            let fetcher = RemoteImageFetcher(transport: ControlledImageBody(response: response, body: body))
            let handler = RemoteImageSchemeHandler(fetcher: fetcher, slots: RemoteImageFetchSlots(limit: 1),
                                                   cache: cache)
            _ = handler.begin(trackers: TrackerHosts([]))
            let token = handler.token(for: url)
            let task = RecordingImageSchemeTask(url: URL(string: "pillar-image:\(token)")!)
            handler.webView(webView, start: task)

            sender.yield(first)
            if status == 200 {
                try #require(await eventually { task.data == first })
                #expect(task.response?.mimeType == "image/png")
                #expect(task.response?.expectedContentLength == 6)
                #expect(!task.finished)
                #expect(task.error == nil)
                #expect(await cache.image(at: url, generation: cache.generation) == nil)
                if shouldComplete { sender.yield(Data(complete.suffix(3))) }
            }
            sender.finish()
            try #require(await eventually { task.finished || task.error != nil })

            let stored = await cache.image(at: url, generation: cache.generation)
            if shouldComplete {
                #expect(task.data == complete)
                #expect(task.finished)
                #expect(stored?.data == complete)
                #expect(stored?.mimeType == "image/png")
                try await cache.removeAllFiles()
            } else {
                #expect(!task.finished)
                #expect(stored == nil)
                #expect(!FileManager.default.fileExists(atPath: folder.path))
                if status == 200 {
                    #expect(task.error as? URLError == URLError(.networkConnectionLost))
                } else {
                    #expect(task.error.map { "\($0)" } == "status(\(status))")
                    #expect(task.response == nil)
                    #expect(task.data.isEmpty)
                }
            }
        }
    }

    /// FR-25: a failed fetch leaves nothing on disk, and sign-out erases cached images and prevents a
    /// request already under way from writing its bytes when it eventually finishes.
    @Test func signOutErasesRemoteImagesEvenWithAFetchUnderWay() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "RemoteImages-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = RemoteImageCache(folder: folder)
        let url = URL(string: "https://www.example.com/logo.png")!
        let other = URL(string: "https://www.example.com/other.png")!
        let host = try Host()
        defer { host.close() }
        let offline = ServedImages(logoPNG, offline: true)
        let first = MailWebPage(open: { _ in }, trackers: TrackerHosts([]), fetcher: offline, remoteImageCache: cache)
        host.show(first.webView)
        let html = #"<img id="logo" src="https://www.example.com/logo.png">"#
        try await first.load(html)
        #expect(offline.asked == [url])
        #expect(await cache.image(at: url, generation: cache.generation) == nil)
        try await cache.store(logoPNG, mimeType: "image/png", at: other, generation: cache.generation)

        let mail = MailModel(store: try MailStore.inMemory(), syncer: ScriptedSyncer(),
                             attachments: FakeAttachmentCache(), sender: FakeMailSender(), drafts: .temporary(),
                             remoteImageCache: cache)
        let held = HeldImages(logoPNG)
        let second = MailWebPage(open: { _ in }, trackers: TrackerHosts([]), fetcher: held,
                                  remoteImageCache: cache)
        host.show(second.webView)
        let load = Task { try await second.load(html) }
        while held.started == 0 { await Task.yield() }
        try await mail.eraseAll()
        held.answer()
        try await load.value
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        #expect(await cache.image(at: other, generation: cache.generation) == nil)
        #expect(await cache.image(at: url, generation: cache.generation) == nil)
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

    /// A later page gets a turn while the first page still has images waiting in WebKit.
    @Test func aSecondPageGetsAFetchBeforeTheFirstPageDrains() async throws {
        let fetcher = HeldImages(logoPNG)
        defer { fetcher.answer() }
        let slots = RemoteImageFetchSlots(limit: 1)
        let host = try Host()
        defer { host.close() }
        let first = MailWebPage(open: { _ in }, trackers: TrackerHosts([]), fetcher: fetcher, fetchSlots: slots)
        let second = MailWebPage(open: { _ in }, trackers: TrackerHosts([]), fetcher: fetcher, fetchSlots: slots)
        host.show(first.webView)
        let html = (0..<10).map {
            "<img src='https://www.example.com/first-\($0).png' width='20' height='20'>"
        }.joined()
        let firstLoad = Task { try await first.load(html) }
        try #require(await eventually { fetcher.started == 1 && slots.waitingPages == 1 })
        host.show(second.webView)
        let secondLoad = Task {
            try await second.load("<img src='https://www.example.com/second.png' width='20' height='20'>")
        }
        try #require(await eventually { slots.waitingPages == 2 })
        for started in 2...3 {
            fetcher.answerNext()
            try #require(await eventually { fetcher.started == started })
        }
        #expect(fetcher.asked.last?.lastPathComponent == "second.png")
        #expect(fetcher.most == 1)
        fetcher.answer()
        try await secondLoad.value
        try await firstLoad.value
        #expect(fetcher.started == 11)
    }

    @Test func cancellingWaitingImagesLeavesTheOtherPageInLine() {
        let slots = RemoteImageFetchSlots(limit: 1)
        let first = UUID(), second = UUID()
        let running = UUID(), cancelled = UUID(), next = UUID()
        var starts: [UUID] = []
        for (place, page) in [(running, first), (cancelled, first), (next, second)] {
            slots.wait(place, on: page) {
                starts.append(place)
                return true
            }
        }
        slots.cancelWaiting(cancelled, on: first)
        #expect(starts == [running])
        slots.leave(running)
        slots.leave(running)
        #expect(starts == [running, next])
        slots.leave(next)
    }

    /// FR-25: a mail shows before its remote images arrive. An image host that takes the connection and never
    /// answers holds up neither the mail's text nor its height.
    @Test func anImageHostThatNeverAnswersHoldsUpNothing() async throws {
        let silent = try await PixelListener(answers: false)
        defer { silent.stop() }
        let host = try Host()
        defer { host.close() }
        let page = try await Self.page(.plain)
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
        #if os(macOS)
        let wide = try solidPNG(width: 900, height: 60)
        #else
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let wide = UIGraphicsImageRenderer(size: CGSize(width: 900, height: 60), format: format).pngData { context in
            UIColor.gray.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 900, height: 60))
        }
        #endif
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
        // A new page's settings, as the app makes one. It loads nothing, so it costs no content process.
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
        let page = try await Self.page(.plain)
        let heights = Heights()
        page.onHeight = { heights.last = $0 }
        host.show(page.webView)
        let paragraphs = (1...40).map { "<p>Paragraph \($0) of a long mail.</p>" }.joined()
        try await page.load(paragraphs)
        #expect(await eventually { heights.last > 1000 }, "Height: \(heights.last)")
        #if os(iOS)
        #expect(!page.webView.scrollView.isScrollEnabled)
        #endif
        let scrollHeight = try await page.evaluate("String(document.documentElement.scrollHeight)")
        #expect(Double(scrollHeight).map { abs($0 - heights.last) < 2 } == true,
                "Page \(scrollHeight), view \(heights.last)")
    }

    /// The view is as tall as the page however the mail ends: in text after a block, in a line break, in an inline
    /// element, in a block whose margin collapses with the body's, or in an element that makes no box after one.
    @Test(arguments: ["<p>One</p>Trailing text", "Hi<br>there", "<p>One</p><span>Inline</span>",
                      "<p>One</p><p>Two</p>", "<p>One</p>Trailing text<!-- end -->\n",
                      #"<p>One</p><div style="display:none">x</div>"#, "<p>One</p><style>p{color:#333}</style>"])
    func theWebViewIsAsTallAsAMailEndingIn(html: String) async throws {
        let host = try Host()
        defer { host.close() }
        let page = try await Self.page(.plain)
        let heights = Heights()
        page.onHeight = { heights.last = $0 }
        host.show(page.webView)
        try await page.load(html)
        #expect(await eventually { heights.last > 1 }, "Height: \(heights.last)")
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
        // A new page, not a shared one (decision 0183): the count of heights is from a page's first load.
        let page = MailWebPage(open: { _ in })
        let heights = Heights()
        page.onHeight = { height in
            heights.all.append(height)
            page.webView.frame.size.height = height
        }
        host.show(page.webView)
        try await page.load(html)
        #expect(await eventually { !heights.all.isEmpty })
        #expect(await page.settles(), "The page never settled")
        let settled = heights.all.count
        // Nothing but time shows the height has stopped changing.
        try await Task.sleep(for: .seconds(2))
        #expect(heights.all.count == settled, "Still changing: \(heights.all)")
        #expect(heights.all.count <= 3, "Heights: \(heights.all)")
        #expect(heights.last < 500, "Heights: \(heights.all)")
    }

    /// A view that gets wider gets shorter: the mail's lines wrap less, and the height follows them down.
    @Test func theHeightShrinksWhenTheViewGetsWider() async throws {
        let host = try Host()
        defer { host.close() }
        let page = try await Self.page(.plain)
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
        #expect(await page.settles(), "The page never settled")
        let narrow = heights.last

        page.webView.frame.size.width = 700
        #expect(await eventually { heights.last < narrow * 0.75 }, "Narrow \(narrow), wide \(heights.last)")
        #expect(await page.settles(), "The page never settled")
        let content = try await page.evaluate("String(\(MailHeight.script))")
        #expect(Double(content).map { abs($0 - heights.last) < 2 } == true,
                "Content \(content), view \(heights.last)")
    }

    /// A mail that fits a narrow view still fits once the view gets wider: it stays at full size, and its height is
    /// its content's, even when WebKit lays the content out at the new width before its viewport catches up.
    @Test func aMailThatFitsStaysAtFullSizeWhenTheViewGetsWider() async throws {
        let host = try Host()
        defer { host.close() }
        let page = try await Self.page(.plain)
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
        #expect(await page.settles(), "The page never settled")
        #expect(page.webView.pageZoom == 1)
        let narrow = heights.last

        page.webView.frame.size.width = 700
        #expect(await eventually { heights.last < narrow * 0.75 }, "Narrow \(narrow), wide \(heights.last)")
        #expect(await page.settles(), "The page never settled")
        #expect(page.webView.pageZoom == 1, "Zoom \(page.webView.pageZoom)")
        let content = try await page.evaluate("String(\(MailHeight.script))")
        #expect(Double(content).map { abs($0 - heights.last) < 2 } == true,
                "Content \(content), view \(heights.last)")
        #expect(try await page.evaluate("String(window.innerWidth)") == "700")
    }

    /// FR-27: the app restores its viewport from WebKit's parsed DOM, including a viewport the former Swift
    /// strip missed. These are the form and two formatting-element shapes from review 6431561890, a comment
    /// with an unclosed quote, combining marks after a quote and a closing angle, and the end of a long mail.
    @Test(arguments: [
        "<html><head>VIEWPORT</head><body><p>Hello</p></body></html>",
        "<html><body>VIEWPORT<p>Hello</p></body></html>",
        "<!-- <meta content=' -->VIEWPORT<p>Hello</p>",
        "<meta content='x'\u{301}>\u{301}VIEWPORT<p>Hello</p>",
        "<form><svg></form><style>VIEWPORT</style>",
        "<p><b></p><svg></b><style><!--</style>VIEWPORT-->",
        "<b><b><b><b></b></b></b><div><svg></b><style>VIEWPORT</style>",
        String(repeating: "<p>A paragraph of a long mail.</p>", count: 4_000) + "VIEWPORT",
        "<form id='head' name='getElementsByTagName'><input name='removeChild'></form>"
            + "<img name='createElement'><img name='appendChild'>VIEWPORT<p>Hello</p>",
    ])
    func theParsedMailsViewportIsRestored(shape: String) async throws {
        let host = try Host()
        defer { host.close() }
        let page = try await Self.page(.plain)
        let heights = Heights()
        page.onHeight = { heights.all.append($0) }
        host.show(page.webView)
        let viewport = #"<meta name="viewport" content="width=600">"#
        try await page.load(shape.replacingOccurrences(of: "VIEWPORT", with: viewport))
        #expect(await eventually { !heights.all.isEmpty })
        #expect(page.webView.pageZoom == 1)
        let width = try #require(Double(try await page.evaluate("String((\(MailWidth.script))[1])")))
        #expect(abs(width - page.webView.bounds.width) < 1, "Layout viewport \(width)")
        #expect(try await page.evaluate("String(document.querySelectorAll('meta[name=viewport]').length)") == "1")
        #expect(try await page.evaluate("document.querySelector('meta[name=viewport]').content")
            == "width=device-width, initial-scale=1")
    }

    /// FR-27: a mail that sets its own fixed-width viewport is still fitted to the view, and is measured only a few
    /// times. The app's viewport wins over the mail's (decision 0060), so the layout viewport is the view's width.
    @Test(arguments: [
        ("width=600", true), ("width=900", true), ("width=600", false), ("width=320, initial-scale=2", false),
    ])
    func aMailWithItsOwnViewportFitsAndSettles(viewport: String, wide: Bool) async throws {
        let host = try Host()
        defer { host.close() }
        // A new page, not a shared one (decision 0183): the count of heights is from a page's first load.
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
        #expect(await page.settles(), "The page never settled")
        let settled = heights.all.count
        // Nothing but time shows the page has stopped measuring.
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

    /// FR-27 (decision 0121, PILLAR-251): a mail made for the device's width, in a box wider than the screen, is shown
    /// at full size with its layout for phones, not zoomed out into its layout for wide screens. Again after the view
    /// is widened, where its rules for wide screens apply and its box is as wide as its sender made it, and narrowed.
    @Test func aMailMadeForTheDevicesWidthKeepsItsPhoneLayout() async throws {
        let host = try Host()
        defer { host.close() }
        let page = try await Self.page(.plain)
        let heights = Heights()
        page.onHeight = { height in
            heights.all.append(height)
            page.webView.frame.size.height = height
        }
        host.show(page.webView)
        let inset = "getComputedStyle(document.getElementById('inset')).marginLeft"
        let outer = "String(document.getElementById('outer').getBoundingClientRect().width)"
        try await page.load(OddMail.responsiveNewsletter)
        #expect(await eventually { !heights.all.isEmpty })
        #expect(page.webView.pageZoom == 1, "Zoom \(page.webView.pageZoom)")
        #expect(try await page.evaluate(inset) == "25px")
        #expect(try await page.evaluate(outer) == "390")

        for (width, margin, box) in [(CGFloat(800), "75px", "650"), (390, "25px", "390")] {
            let measured = heights.all.count
            page.webView.frame.size.width = width
            #expect(await eventually { heights.all.count > measured }, "Not measured at \(width)")
            #expect(await page.settles(), "The page never settled at \(width)")
            #expect(page.webView.pageZoom == 1, "Zoom \(page.webView.pageZoom) at \(width)")
            #expect(try await page.evaluate(inset) == margin)
            #expect(try await page.evaluate(outer) == box)
        }
    }

    /// The boxes that are capped: with padding and margins outside their width, one in another, one inside padding
    /// that is narrower than the page, a flex item, and one in a mail whose names collide with what the script uses.
    @Test(arguments: [
        #"<div style="width:600px;padding:0 20px;margin:0 10px;border:1px solid">BODY</div>"#,
        #"<div style="width:650px"><div style="width:600px">BODY</div></div>"#,
        #"<div style="padding:0 30px"><div style="width:380px">BODY</div></div>"#,
        #"<div style="display:flex"><div style="flex:0 0 600px">BODY</div></div>"#,
        #"<form><input name="style"><input name="parentElement"></form><img name="body" src="data:,">"#
            + #"<div id="pillar.deviceWidth" style="width:650px">BODY</div>"#,
    ])
    func aBoxTooWideForThePhoneIsCapped(shape: String) async throws {
        let (page, zoom) = try await Self.fitted(shape, viewport: "width=device-width")
        #expect(zoom == 1, "Zoom \(zoom)")
        #expect(try await page.evaluate("String(document.documentElement.scrollWidth <= window.innerWidth)") == "true")
    }

    /// Mails of a box 650 pixels wide that is never capped, or not for good: each one's viewport and markup.
    private nonisolated static let zoomedMails: [(viewport: String, shape: String)] = {
        let table = #"<table width="650"><tr><td>BODY</td></tr></table>"#
        let box = { (content: String) in #"<div id="box" style="width:650px">\#(content)</div>"# }
        let phone = "width=device-width"
        return [
            ("", box("BODY")),
            ("width=650", box("BODY")),
            (phone, box(table)),
            // Capped, these fit the page but hide part of the mail: in the capped box itself, or in one inside it.
            (phone, "<style>#box{overflow:hidden}</style>" + box(table)),
            (phone, box(#"<div style="overflow:hidden">\#(table)</div>"#)),
            (phone, "<style>#box{overflow:hidden;display:flex}p{flex:0 0 325px}</style>" + box("<p>BODY</p><p>BODY</p>")),
            (phone, "<style>#box{overflow:hidden;position:relative;height:90px}"
                + "p{position:absolute;left:400px;width:250px}</style>" + box("<p>BODY</p>")),
            (phone, "<style>#box{overflow:hidden;text-overflow:ellipsis}</style>" + box(table)),
            // Or past its left edge, which the page's scroll width doesn't count.
            (phone, #"<style>table{direction:ltr}#box{direction:rtl}</style>"# + box(table)),
            (phone, box(#"<table width="600" align="right"><tr><td>BODY</td></tr></table>"#)),
            // Or below a fixed height, clipped or drawn over the next paragraph.
            (phone, "<style>#box{height:90px;overflow:hidden}</style>" + box("BODY")),
            (phone, "<style>#box{height:90px}</style>" + box("BODY") + "<p>Next</p>"),
        ]
    }()

    #if os(iOS)
    /// A mail is zoomed out as before, with its sender's styles untouched, when it isn't made for the device's width,
    /// or when it is and capping its boxes wouldn't make it fit, or would hide part of it.
    ///
    /// iPhone only: on the Mac the two mails of a box below a fixed height stay capped at full size (PILLAR-379).
    @Test(arguments: zoomedMails)
    func aMailThatCappingDoesntFitIsZoomed(viewport: String, shape: String) async throws {
        let (page, zoom) = try await Self.fitted(shape, viewport: viewport)
        #expect(abs(zoom - page.webView.bounds.width / 650) < 0.02, "Zoom \(zoom)")
        #expect(try await page.evaluate("document.getElementById('box').getAttribute('style')") == "width:650px")
    }
    #endif

    /// A long line in a `<pre>`, as in a quoted diff, wraps rather than zooming the whole mail out (decision 0190).
    /// A mail that keeps its own `white-space` is zoomed as any wide mail is.
    @Test(arguments: [("", true), ("white-space:pre", false)])
    func aLongPreformattedLineWraps(style: String, wraps: Bool) async throws {
        let line = String(repeating: "quoted words ", count: 20)
        let host = try Host()
        defer { host.close() }
        let page = MailWebPage(open: { _ in })
        host.show(page.webView)
        try await page.load("<pre style=\"\(style)\">\(line)</pre>")
        #expect(await page.settles())
        #expect((page.webView.pageZoom == 1) == wraps, "Zoom \(page.webView.pageZoom)")
    }

    /// Images that arrive after the first measurement can undo the caps: one wider than the screen leaves the mail
    /// zoomed out with its sender's styles as they were, also when it is in a box that would clip it.
    @Test(arguments: ["", "overflow:hidden"])
    func anImageThatLoadsLaterUndoesTheCaps(clip: String) async throws {
        #if os(macOS)
        let wide = try solidPNG(width: 650, height: 60)
        #else
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let wide = UIGraphicsImageRenderer(size: CGSize(width: 650, height: 60), format: format).pngData { context in
            context.fill(CGRect(x: 0, y: 0, width: 650, height: 60))
        }
        #endif
        let cache = CountingCache(remote: ["2": wide], network: .held)
        let host = try Host()
        defer { host.close() }
        let page = MailWebPage(
            open: { _ in },
            images: MailImages(messageID: InlineFixture.messageID, parts: InlineFixture.parts, cache: cache))
        let heights = Heights()
        page.onHeight = { heights.all.append($0) }
        host.show(page.webView)
        let style = "width:650px;\(clip)"
        let loading = Task {
            try await page.load(#"<!doctype html><html><head><meta name="viewport" content="width=device-width">"#
                + "<style>body{margin:0}</style></head><body><div id='box' style='\(style)'><p>Hello</p>"
                + "<img src='cid:\(InlineFixture.contentID)' alt='' style='max-width:none'></div></body></html>")
        }
        #expect(await eventually { !heights.all.isEmpty }, "The mail was never measured")
        #expect(page.webView.pageZoom == 1, "Zoomed before the image arrived: \(page.webView.pageZoom)")
        #expect(try await page.evaluate("String(document.getElementById('box').offsetWidth)") == "390")
        await cache.release()
        _ = await loading.result
        let view = page.webView.bounds.width
        #expect(await eventually { abs(page.webView.pageZoom - view / 650) < 0.02 }, "Zoom \(page.webView.pageZoom)")
        #expect(try await page.evaluate("document.getElementById('box').getAttribute('style')") == style)
    }

    /// A page showing `shape`, `BODY` in it filled with text, under the mail's own `viewport`, and the zoom it settles at.
    private static func fitted(_ shape: String, viewport: String) async throws -> (MailWebPage, CGFloat) {
        let host = try Host()
        defer { host.close() }
        let page = try await Self.page(.plain)
        let heights = Heights()
        page.onHeight = { heights.all.append($0) }
        host.show(page.webView)
        let meta = viewport.isEmpty ? "" : #"<meta name="viewport" content="\#(viewport)">"#
        let text = "A paragraph of a newsletter that wraps on a phone. "
        try await page.load("<!doctype html><html><head>\(meta)<style>body{margin:0}</style></head><body>"
            + shape.replacingOccurrences(of: "BODY", with: String(repeating: text, count: 5)) + "</body></html>")
        #expect(await eventually { !heights.all.isEmpty })
        #expect(await page.settles(), "The page never settled")
        return (page, page.webView.pageZoom)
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
        let page = try await Self.page(.plain)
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
        // This test, `aMailThatKeepsEndingTheProcessStopsLoadingAgain`, `aLongOpenMailRegainsItsReloadBudget`,
        // `reopeningTheThreadResetsTheReloadCount` and `aReloadIssuesNewTokens` end a page's content process: each has a
        // new page, not a shared one (decision 0183).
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
        let reported = Reports()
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

    @Test func aLongOpenMailRegainsItsReloadBudget() async throws {
        let host = try Host()
        defer { host.close() }
        var now = ContinuousClock.now
        let page = MailWebPage(open: { _ in }, now: { now })
        let (ends, ended) = AsyncStream<Bool>.makeStream()
        page.onContentProcessEnd = { ended.yield($0) }
        var next = ends.makeAsyncIterator()
        host.show(page.webView)
        try await page.load("<p id='t'>Hello</p>")
        for attempt in 0..<7 {
            if attempt == 3 { now = now.advanced(by: .seconds(300)) }
            try page.endContentProcess()
            try #require(await next.next() == (attempt < 6))
            if attempt < 6 {
                try #require(await page.shows("Hello"))
                try #require(await eventually { !page.webView.isLoading })
            }
        }
    }

    #if os(iOS)
    @Test func theFooterAppearsAtTheMeasuredHeightBeforeAStalledImageFinishes() async throws {
        let silent = try await PixelListener(answers: false)
        defer { silent.stop() }
        let host = try Host()
        defer { host.close() }
        let html = """
            <p id="t">This text should appear at once.</p>
            <img src="https://127.0.0.1:\(silent.port)/slow.png" width="300" height="200">
            """
        for _ in 0..<2 {
            let footer = Reports()
            let controller = UIHostingController(rootView: MailWebView(html: html, accessibilityID: "mail-body") {
                Button("Reply") {}
                    .onAppear { footer.count += 1 }
            })
            host.show(controller.view)
            controller.view.frame.size = CGSize(width: 390, height: 600)
            controller.view.layoutIfNeeded()
            #expect(footer.count == 0)

            let webView = try #require(await Self.webView(in: controller.view))
            #expect(await eventually { footer.count == 1 && webView.bounds.height > 200 })
            #expect(await webView.shows("This text should appear at once."))
            #expect(webView.isLoading)
            controller.view.removeFromSuperview()
        }
    }

    /// FR-27: once the reload cap is reached, the thread shows the mail's text, not a blank web view.
    @Test func aMailThatKeepsEndingTheProcessShowsAsText() async throws {
        let host = try Host()
        defer { host.close() }
        let html = "<p id='t'>Hello</p><p>Second line</p>"
        let shownText = Reports()
        var view = MailWebView(html: html, accessibilityID: "mail-body") { EmptyView() }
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
    #endif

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

    #if os(iOS)
    @MainActor private static func webViewIfAny(in view: UIView) -> WKWebView? {
        if let web = view as? WKWebView { return web }
        for sub in view.subviews { if let found = webViewIfAny(in: sub) { return found } }
        return nil
    }

    @MainActor private static func webView(in view: UIView) async throws -> WKWebView? {
        _ = await eventually { webViewIfAny(in: view) != nil }
        return webViewIfAny(in: view)
    }
    #endif

    fileprivate static let text = "String(document.getElementById('t') && document.getElementById('t').textContent)"

    /// The kinds of page the suite's tests share (decision 0183): `MailWebPage(open: { _ in })`, and the same with
    /// `trackers: TrackerHosts([])`.
    enum SharedPage { case plain, noTrackers }

    private static var sharedPages: [SharedPage: MailWebPage] = [:]

    /// A page as a new one would be, for a test that would make one of `kind` and proves nothing about a new page itself:
    /// not its first load, its content process or a height count from its first load. A new web view costs a new
    /// content process, about 0.8 s, and a load into this one about 10 ms, so the suite keeps one page of each kind and
    /// resets it before each test takes it (`MailWebPage.resetForNextTest()`, tested by
    /// `aSharedPageIsResetForTheNextTest`). A page the reset can't bring back to that state, still loading, with no
    /// content process or another delegate, is dropped for a new one, with a line in the test log saying why, since each
    /// drop costs a new view's time again. The page isn't in a window: show it as a new one.
    private static func page(_ kind: SharedPage) async throws -> MailWebPage {
        if let page = sharedPages[kind] {
            page.webView.removeFromSuperview()
            page.webView.frame = CGRect(x: 0, y: 0, width: 320, height: 1)
            var dropped: String?
            do { try await page.resetForNextTest() } catch { dropped = "its reset threw \(error)" }
            if dropped == nil, !(await page.settles()) { dropped = "it never settled" }
            if dropped == nil, page.webView.isLoading { dropped = "it was still loading" }
            if dropped == nil, page.webView.processID <= 0 { dropped = "it had no content process" }
            if dropped == nil, page.webView.navigationDelegate !== page { dropped = "its view had another delegate" }
            guard let dropped else { return page }
            print("MailWebPageTests: the shared \(kind) page was dropped for a new one: \(dropped)")
            sharedPages[kind] = nil
        }
        let page = switch kind {
        case .plain: MailWebPage(open: { _ in })
        case .noTrackers: MailWebPage(open: { _ in }, trackers: TrackerHosts([]))
        }
        sharedPages[kind] = page
        return page
    }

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

/// FR-27: a mail is laid out as its sender's markup asks (PILLAR-154, decision 0068). Mail 17 and 18 of the odd-mail
/// set, made up on example.com, in the real web view and, for the sender's spacing, beside an ordinary web view
/// loading the same markup, which lays it out as Safari does.
extension MailWebPageTests {
    /// Mail 17 with its banner served from the message's own parts, as the thread shows it.
    private static func notification(banner: String = #"width="560" height="168""#) -> String {
        OddMail.notification.replacingOccurrences(
            of: #"src="cid:\#(OddMail.notificationImage)" width="560" height="168""#,
            with: #"src="cid:\#(InlineFixture.contentID)" "# + banner)
    }

    /// The layout of mail 17 or 18 as the app's own script reads it: each element's box, a few computed styles, and
    /// the document's mode, as JSON.
    private static let layout = """
        (() => {
          const box = (id) => {
            const node = document.getElementById(id);
            if (!node) { return null; }
            const r = node.getBoundingClientRect();
            return {top: r.top, bottom: r.bottom, left: r.left, width: r.width, height: r.height};
          };
          const style = (id) => {
            const node = document.getElementById(id);
            return node ? getComputedStyle(node) : null;
          };
          const ids = ['content', 'banner', 'heading', 'first', 'second', 'third', 'footer-first', 'footer-second', 'link',
                       'coloured'];
          return JSON.stringify({
            mode: document.compatMode,
            boxes: Object.fromEntries(ids.map((id) => [id, box(id)])),
            padding: style('content') && [style('content').paddingTop, style('content').paddingLeft],
            margin: style('first') && style('first').marginBottom,
            bodyMargin: getComputedStyle(document.body).marginLeft,
            font: style('first') && style('first').fontFamily,
            link: style('link') && style('link').color,
            coloured: style('coloured') && style('coloured').color,
            fit: style('banner') && style('banner').objectFit,
          });
        })()
        """

    private struct Layout: Decodable {
        struct Box: Decodable, CustomStringConvertible {
            let top, bottom, left, width, height: Double
            var description: String { "\(width) by \(height) at \(left), \(top)" }
        }
        let mode: String
        let boxes: [String: Box?]
        let padding: [String]?
        let margin: String?
        let bodyMargin: String
        let font: String?
        let link: String?
        let coloured: String?
        let fit: String?

        /// The element's box, or one of NaNs, which fails every comparison, with an issue recorded.
        func box(_ id: String) -> Box {
            if let box = boxes[id] ?? nil { return box }
            Issue.record("The mail has no \(id)")
            return Box(top: .nan, bottom: .nan, left: .nan, width: .nan, height: .nan)
        }
        /// The gap from the bottom of `above` to the top of `below`.
        func gap(_ above: String, _ below: String) -> Double { box(below).top - box(above).bottom }
    }

    private static func layout(of webView: WKWebView) async throws -> Layout {
        let value = try await webView.evaluateJavaScript(layout, in: nil, contentWorld: .defaultClient)
        return try JSONDecoder().decode(Layout.self, from: Data(try #require(value as? String).utf8))
    }

    /// The same markup in an ordinary web view, which lays it out as Safari does: no policy, no app style.
    ///
    /// A new view each time, not a shared one (decision 0183): a view that has shown a page lays the next one out from
    /// what it showed before, whatever is emptied. Reused, it laid a mail with no viewport tag out in a 1560 by 244
    /// viewport, with its paragraphs 964 wide and 27 tall, or in a 78 by 12 one, with them 6 points further left and 8
    /// higher, where a new view lays them out 374 wide and 20 tall at 8 from the left and 50 from the top, before it has
    /// a viewport at all (PILLAR-401's review). The wait is on this load's own end.
    private static func reference(_ html: String, in host: Host) async throws -> Layout {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: .zero, configuration: configuration)
        let loads = NavigationEnds()
        webView.navigationDelegate = loads
        host.show(webView)
        let navigation = try #require(webView.loadHTMLString(html, baseURL: nil))
        try #require(await eventually { loads.ended.contains(ObjectIdentifier(navigation)) }, "The reference never loaded")
        return try await layout(of: webView)
    }

    #if os(iOS)
    /// FR-27: mail 17 keeps its sender's spacing. Its paragraphs are as far apart as its `<style>` says, its
    /// content cell has the padding it sets, its footer's paragraphs keep WebKit's own margins, and each gap is the
    /// one an ordinary web view lays the same markup out with. The comment before its doctype doesn't put it in
    /// quirks mode, which collapses a cell's first and last paragraph margins and the space under an inline image.
    ///
    /// iPhone only: on the Mac the gap under the scaled banner is 1.05 points off the ordinary web view's (PILLAR-379).
    @Test func aMailKeepsItsSendersSpacing() async throws {
        let host = try Host()
        defer { host.close() }
        let cache = CountingCache(remote: ["2": logoPNG])
        let page = MailWebPage(
            open: { _ in },
            images: MailImages(messageID: InlineFixture.messageID, parts: InlineFixture.parts, cache: cache))
        host.show(page.webView)
        let html = Self.notification()
        try await page.load(html)
        let app = try await Self.layout(of: page.webView)
        let safari = try await Self.reference(html, in: host)

        #expect(app.mode == "CSS1Compat")
        #expect(app.padding == ["24px", "28px"])
        #expect(app.margin == "14px")
        // The values the fixture's CSS sets: 14 between paragraphs, 12 under the heading, 28 of padding at the left.
        #expect(abs(app.gap("first", "second") - 14) < 0.5, "\(app.boxes)")
        #expect(abs(app.gap("heading", "first") - 12) < 0.5, "\(app.boxes)")
        #expect(abs(app.box("heading").left - app.box("content").left - 28) < 0.5, "\(app.boxes)")
        #expect(abs(app.box("banner").top - app.box("content").top - 24) < 0.5, "\(app.boxes)")
        // WebKit's own margin of 1em between the footer's paragraphs, 12 at its 12-pixel font.
        #expect(abs(app.gap("footer-first", "footer-second") - 12) < 0.5, "\(app.boxes)")
        // 14 under the last paragraph, 24 and 4 of the cells' padding, and 12 above the footer's first paragraph,
        // which quirks mode would collapse to nothing.
        #expect(abs(app.gap("third", "footer-first") - 54) < 0.5, "\(app.boxes)")
        // Every gap as the ordinary web view has it. Only the app scales the banner to the cell, so the text wraps
        // at other widths and the gaps are measured between neighbours. The gap under the banner holds the line's
        // descent below an inline image, which is a fraction of a point off for the scaled one.
        for (above, below) in [("banner", "heading"), ("heading", "first"), ("first", "second"), ("second", "third"),
                               ("third", "footer-first"), ("footer-first", "footer-second")] {
            #expect(abs(app.gap(above, below) - safari.gap(above, below)) < 1,
                    "\(above) to \(below): \(app.gap(above, below)), Safari \(safari.gap(above, below))")
        }
        #expect(safari.mode == app.mode)
    }
    #endif

    /// A mail that sets no margin of its own on its body gets the page's 16 pixels at each side, and a mail that
    /// sets one keeps it, so it can reach the screen's edges (decision 0191).
    @Test(arguments: [("", 16.0), ("<style>body{margin:0}</style>", 0.0)])
    func aMailsOwnBodyMarginReplacesThePages(style: String, margin: Double) async throws {
        let host = try Host()
        defer { host.close() }
        let page = try await Self.page(.plain)
        host.show(page.webView)
        try await page.load(style + OddMail.plainNotification)
        let app = try await Self.layout(of: page.webView)
        #expect(app.bodyMargin == "\(Int(margin))px")
        #expect(abs(app.box("first").left - margin) < 0.5, "\(app.boxes)")
    }

    /// FR-25, FR-27: an image with a declared size takes its box before it loads, so the text below it doesn't move
    /// when it arrives. The image's part (a 160 by 48 logo) is held until the test releases it, as a slow host holds
    /// a response; the mail's first paragraph and the page's height are the same before and after. A width and
    /// height in pixels, from attributes or an inline style, keep their declared shape, scaled down to the cell, 334
    /// wide (560 by 168 becomes 334 by 100.2), in any mix of the two, also when the logo's own shape differs (300 by
    /// 300 stays 300 by 300, 560 by 300 becomes 334 by 178.9): the same shape an ordinary web view gives the markup.
    /// A percent width keeps the height the mail declared, and a height alone keeps it with the logo drawn at its
    /// own shape inside the box.
    @Test(arguments: zip([
        #"width="560" height="168""#, #"width="100%" height="168""#, #"height="168""#, #"style="height:168px""#,
        #"style="width:560px;height:168px""#, #"width="560" height="168" style="display:block;width:100%""#,
        #"width="300" height="300""#, #"width="560" height="300""#, #"style="width:300px;height:300px""#,
        #"style="width:560px" height="168""#, #"width="560" style="height:168px""#,
    ], [100.2, 168, 168, 168, 100.2, 100.2, 300, 178.9, 300, 100.2, 100.2]))
    func anImagesSpaceIsHeldBeforeItLoads(banner: String, height: Double) async throws {
        let host = try Host()
        defer { host.close() }
        let cache = CountingCache(remote: ["2": logoPNG], network: .held)
        let page = MailWebPage(
            open: { _ in },
            images: MailImages(messageID: InlineFixture.messageID, parts: InlineFixture.parts, cache: cache))
        let heights = Heights()
        page.onHeight = { height in
            heights.last = height
            page.webView.frame.size.height = height
        }
        host.show(page.webView)
        let loading = Task { try await page.load(Self.notification(banner: banner)) }
        #expect(await eventually { !heights.all.isEmpty }, "The mail was never measured")
        #expect(await page.settles(), "The page never settled")
        let before = try await Self.layout(of: page.webView)
        let heightBefore = heights.last
        #expect(page.webView.isLoading, "The image wasn't held, so this tested nothing")
        await cache.release()
        _ = await loading.result
        #expect(await page.settles(), "The page never settled once the image loaded")
        let after = try await Self.layout(of: page.webView)

        #expect(abs(before.box("banner").height - height) < 0.5, "Banner before it loaded: \(before.box("banner"))")
        #expect(abs(after.box("banner").height - height) < 0.5, "Banner once loaded: \(after.box("banner"))")
        #expect(before.box("banner").width <= 334.5 && after.box("banner").width <= 334.5)
        // With no width declared, the box has no width until the image's own shape is known, as in Safari.
        #expect(!banner.contains("width") || abs(before.box("banner").width - after.box("banner").width) < 0.5,
                "Banner \(before.box("banner")), then \(after.box("banner"))")
        #expect(after.fit == (banner.contains("width") ? "fill" : "contain"), "object-fit \(after.fit ?? "none")")
        #expect(abs(before.box("first").top - after.box("first").top) < 0.5,
                "The text moved from \(before.box("first").top) to \(after.box("first").top)")
        #expect(abs(heightBefore - heights.last) < 1, "Height \(heightBefore), then \(heights.last)")
        // A width and height in pixels keep the shape an ordinary web view draws, which doesn't cap the width.
        if !banner.contains("%"), banner.contains("width"), banner.contains("height") {
            let safari = try await Self.reference(Self.notification(banner: banner), in: host).box("banner")
            for (when, app) in [("before", before.box("banner")), ("after", after.box("banner"))] {
                #expect(abs(app.width / app.height - safari.width / safari.height) < 0.01,
                        "Banner \(when) it loaded: \(app), Safari \(safari)")
            }
        }
    }

    /// FR-27: an image that declares a height alone but gets its width from the mail's own `<style>` fills that
    /// box, as an ordinary web view draws it: the width isn't the page's to cap, so the logo isn't drawn inside it.
    @Test func anImageSizedByTheMailsStyleFillsItsBox() async throws {
        let host = try Host()
        defer { host.close() }
        let cache = CountingCache(remote: ["2": logoPNG])
        let page = MailWebPage(
            open: { _ in },
            images: MailImages(messageID: InlineFixture.messageID, parts: InlineFixture.parts, cache: cache))
        host.show(page.webView)
        let html = Self.notification(banner: #"height="168""#)
            .replacingOccurrences(of: "</style>", with: "#banner { width: 200px; }\n</style>")
        try await page.load(html)
        let app = try await Self.layout(of: page.webView)
        let safari = try await Self.reference(html, in: host)
        #expect(app.fit == "fill" && safari.fit == "fill", "object-fit \(app.fit ?? "none")")
        #expect(abs(app.box("banner").width - 200) < 0.5 && abs(app.box("banner").height - 168) < 0.5,
                "Banner \(app.box("banner")), Safari \(safari.box("banner"))")
    }

    /// Decision 0068: a sender rule that starts matching after the first image is sized still sets the next height.
    @Test func sizingAnImageKeepsTheSendersHeightOnTheNextImage() async throws {
        let host = try Host()
        defer { host.close() }
        let page = try await Self.page(.plain)
        host.show(page.webView)
        try await page.load("""
            <style>img[style] + img { height: 30px }</style>
            <img width="100" height="100"><img style="width:100px" height="100">
            """)
        #expect(try await page.evaluate("document.images[0].style.aspectRatio") == "100 / 100")
        #expect(try await page.evaluate("getComputedStyle(document.images[1]).height") == "30px")
        #expect(try await page.evaluate("document.images[1].style.height") == "")
    }

    /// Decision 0068: measure a positioned image after sizing the image that sets its containing block's height.
    @Test func sizingAnImageKeepsTheHeightOfAPositionedImage() async throws {
        let host = try Host()
        defer { host.close() }
        let page = try await Self.page(.plain)
        host.show(page.webView)
        try await page.load("""
            <div style="position:relative;width:400px">
              <img style="display:block;width:800px;height:150px">
              <img style="position:absolute;top:0;left:0;width:800px;height:100px;max-height:100%">
            </div>
            """)
        let height = "index => parseFloat(getComputedStyle(document.images[index]).height).toFixed(1)"
        #expect(try await page.evaluate("(\(height))(0)") == "75.0")
        #expect(try await page.evaluate("(\(height))(1)") == "75.0")
        #expect(try await page.evaluate("document.images[1].style.height") == "100px")
    }

    /// FR-27: a mail that sets no font shows in the system font, and one that sets its own keeps it: mail 18 as it
    /// is and with a `<style>` setting Georgia on its body, and mail 17's Helvetica on its paragraphs.
    @Test func aMailWithNoFontShowsInTheSystemFont() async throws {
        let host = try Host()
        defer { host.close() }
        let page = try await Self.page(.plain)
        host.show(page.webView)
        try await page.load(OddMail.plainNotification)
        #expect(try await Self.layout(of: page.webView).font == "-apple-system")
        try await page.load("<style>body { font-family: Georgia, serif; }</style>" + OddMail.plainNotification)
        #expect(try await Self.layout(of: page.webView).font == "Georgia, serif")
        try await page.load(#"<p id="first"><font face="Georgia">Words</font></p>"#)
        #expect(try await page.evaluate("getComputedStyle(document.querySelector('font')).fontFamily") == "Georgia")
        try await page.load(Self.notification())
        #expect(try await Self.layout(of: page.webView).font == "Helvetica, Arial, sans-serif")
    }

    #if os(iOS)
    /// FR-27: a link with no colour of its own takes the app's tint (`AccentColor`, brass); one its sender coloured,
    /// inline or from its `<style>`, keeps that colour.
    ///
    /// iPhone only: the tint is in the app's asset catalogue, and the Mac's run has no app (PILLAR-379).
    @Test func linksTakeTheAppsTintUnlessTheMailColoursThem() async throws {
        let host = try Host()
        defer { host.close() }
        let page = try await Self.page(.plain)
        host.show(page.webView)
        #expect(MailHTML.linkColor == "#7d5f22")
        try await page.load(OddMail.plainNotification)
        let plain = try await Self.layout(of: page.webView)
        #expect(plain.link == "rgb(125, 95, 34)")
        #expect(plain.coloured == "rgb(102, 102, 102)")
        try await page.load("<style>a { color: #0366d6; }</style>" + OddMail.plainNotification)
        #expect(try await Self.layout(of: page.webView).link == "rgb(3, 102, 214)")
        // A colour from `<body link>`, which WebKit applies as its own default, not as a rule of the mail's.
        try await page.load(##"<html><body link="#ff0000"><p><a id="link" href="https://code.example.com/x">x</a></p>"##
            + "</body></html>")
        #expect(try await Self.layout(of: page.webView).link == "rgb(255, 0, 0)")
    }
    #endif

    /// Decision 0183: a shared page that a test left in a bad state comes to the next test as a new page would. The test
    /// leaves it zoomed out on a wide mail in a narrow view, with a load still under way on an image that never answers,
    /// the image check off, a cookie in its data store, a mark in its document, a reader's zoom and scroll, an owner, kept
    /// as `KeptMailPages` keeps a page, and each callback set to record an issue if it is called again. Taken again, it
    /// is the same page with none of that left, and a mail loaded into it measures, fits and lays out as in a new page,
    /// with the same heights reported before its load (none) and the same height and zoom once the view narrows: the next
    /// test's result is the same.
    @Test func aSharedPageIsResetForTheNextTest() async throws {
        let silent = try await PixelListener(answers: false)
        defer { silent.stop() }
        let host = try Host()
        defer { host.close() }
        let wide = #"<table width="900"><tr><td>A</td><td align="right">Last column</td></tr></table>"#
        let page = try await Self.page(.plain)
        host.show(page.webView)
        page.webView.frame.size.width = 200
        let leftLoad = Reports()
        Task {
            try? await page.load("<p id='t'>Left</p><div id='left'></div>" + wide
                + "<img src='https://127.0.0.1:\(silent.port)/slow.png' width='300' height='100'>")
            leftLoad.count += 1
        }
        #expect(await eventually { silent.connections > 0 }, "The image was never asked for")
        #expect(await page.shows("Left"), "The mail left behind never showed")
        #expect(await eventually { page.webView.pageZoom < 1 }, "The wide mail wasn't zoomed out")
        #expect(page.webView.isLoading, "The image answered, so no load was left under way")
        // Kept as `KeptMailPages` keeps a page no view shows: it measures nothing at a new width while kept.
        page.owner = host
        page.beginKeeping(onLost: { Issue.record("A kept page's loss reached the last test's callback") })
        page.checksRemoteImages = false
        page.onHeight = { _ in Issue.record("A height reached the last test's callback") }
        page.onGiveUp = { Issue.record("A give-up reached the last test's callback") }
        page.onContentProcessEnd = { _ in Issue.record("A process end reached the last test's callback") }
        let cookies = page.webView.configuration.websiteDataStore.httpCookieStore
        let cookie = try #require(HTTPCookie(properties: [
            .name: "left", .value: "behind", .domain: "www.example.com", .path: "/",
        ]))
        await cookies.setCookie(cookie)
        #expect(await cookies.allCookies().count == 1)
        #if os(iOS)
        page.webView.scrollView.setZoomScale(page.webView.scrollView.maximumZoomScale, animated: false)
        page.webView.scrollView.contentOffset = CGPoint(x: 30, y: 40)
        #endif

        let again = try await Self.page(.plain)
        #expect(again === page, "A new page came back, so this tested nothing")
        // The load left under way ends with the reset's own.
        #expect(await eventually { leftLoad.count == 1 }, "The load left behind never ended")
        #expect(page.onHeight == nil && page.onGiveUp == nil && page.onContentProcessEnd == nil)
        #expect(page.owner == nil)
        #expect(page.checksRemoteImages)
        #expect(!page.webView.isLoading)
        #expect(!page.isMeasuring)
        #expect(page.height == nil)
        #expect(page.webView.pageZoom == 1)
        #expect(page.webView.superview == nil)
        #expect(page.webView.frame == CGRect(x: 0, y: 0, width: 320, height: 1), "Frame \(page.webView.frame)")
        #expect(await cookies.allCookies().isEmpty, "The cookie was left in the data store")
        #expect(try await page.evaluate("String(document.getElementById('left'))") == "null")
        #if os(iOS)
        #expect(page.webView.scrollView.zoomScale == 1 && page.webView.scrollView.contentOffset == .zero)
        #endif

        // The same mail in the reset page and in a new one, shown and measured as `MailWebView` does.
        let mail = #"<html><head><meta name="viewport" content="width=600"></head><body>"# + wide
            + (1...10).map { "<p>Paragraph \($0) of a newsletter.</p>" }.joined() + "</body></html>"
        // Also every height the callback gets before the mail's own load, and the page measured again at a new width.
        func opened(_ page: MailWebPage) async throws -> [String] {
            let heights = Heights()
            page.onHeight = { height in
                heights.all.append(height)
                page.webView.frame.size.height = height
            }
            host.show(page.webView)
            // The view has just widened from 320 to 390. Once WebKit has laid the reset page's blank document out at
            // the new width (its content size, on iOS), any measurement that starts is under way. On the Mac the new
            // frame starts it at once. A new page has no document to lay out, and measures nothing before its load.
            #if os(iOS)
            if page === again {
                #expect(await eventually { page.webView.scrollView.contentSize.width == page.webView.bounds.width },
                        "The blank document was never laid out at the view's width")
            }
            #endif
            #expect(await page.settles(), "The page never settled before its load")
            let beforeLoad = heights.all
            try await page.load(mail)
            #expect(await eventually { !heights.all.isEmpty }, "The mail was never measured")
            #expect(await page.settles(), "The page never settled")
            var state = [
                "height \(heights.last)", "zoom \(String(format: "%.3f", page.webView.pageZoom))",
                "viewport \(try await page.evaluate("String(window.innerWidth)"))",
                "content \(try await page.evaluate("String(document.documentElement.scrollWidth)"))",
                "frame \(page.webView.frame.size)",
                "viewports \(try await page.evaluate("String(document.querySelectorAll('meta[name=viewport]').length)"))",
            ]
            #if os(iOS)
            state.append("scale \(page.webView.scrollView.zoomScale), offset \(page.webView.scrollView.contentOffset)")
            #endif
            state.append("heights before the load \(beforeLoad)")
            let measured = heights.all.count
            page.webView.frame.size.width = 300
            #expect(await eventually { heights.all.count > measured }, "The page wasn't measured again at 300 wide")
            #expect(await page.settles(), "The page never settled at 300 wide")
            state.append("at 300 wide: height \(heights.last), zoom \(String(format: "%.3f", page.webView.pageZoom))")
            page.webView.removeFromSuperview()
            return state
        }
        let reset = try await opened(page)
        let new = try await opened(MailWebPage(open: { _ in }))
        #expect(reset == new, "Reset \(reset), new \(new)")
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

/// The navigations a web view finished or failed.
@MainActor
private final class NavigationEnds: NSObject, WKNavigationDelegate {
    var ended: Set<ObjectIdentifier> = []

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { ended.insert(ObjectIdentifier(navigation)) }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        ended.insert(ObjectIdentifier(navigation))
    }
}

@MainActor
private final class Reports {
    var count = 0
    var texts: [String] = []
}

#if os(macOS)
/// A borderless window of its own, as wide as a phone, for web views to load in. The bundle has no host app, so this
/// makes the process an application first.
///
/// Its scroll bars are overlay ones, as the iPhone's scroll indicators are, which take none of the page's width. Without
/// this, macOS picks by the pointing device: a Mac with a trackpad gets overlay ones, but CI's VM, with none, gets
/// scroll bars that are always shown and take 17 of the page's 390 points while the web view is shorter than its mail,
/// so the page is laid out 373 wide (PILLAR-379, job 162182610294). The setting is this process's only.
@MainActor
private final class Host {
    let window: NSWindow

    init() throws {
        UserDefaults.standard.setVolatileDomain(["AppleShowScrollBars": "WhenScrolling"],
                                                forName: UserDefaults.argumentDomain)
        _ = NSApplication.shared
        window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 390, height: 844), styleMask: [.borderless],
                          backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.orderFrontRegardless()
    }

    func show(_ view: NSView) {
        view.frame = CGRect(x: 0, y: 0, width: 390, height: max(view.frame.height, 1))
        window.contentView?.addSubview(view)
    }

    func close() {
        window.orderOut(nil)
        window.contentView = nil
    }
}

/// A PNG of one colour, `width` by `height` pixels, as `UIGraphicsImageRenderer` at scale 1 draws one on the iPhone.
/// The pixels are written as bytes: `setColor(_:atX:y:)` with a grey `NSColor` logs two colour space lines a pixel.
private func solidPNG(width: Int, height: Int) throws -> Data {
    let image = try #require(NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4,
        hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: width * 4, bitsPerPixel: 32))
    let pixels = try #require(image.bitmapData)
    for offset in stride(from: 0, to: width * height * 4, by: 4) {
        pixels[offset] = 128
        pixels[offset + 1] = 128
        pixels[offset + 2] = 128
        pixels[offset + 3] = 255
    }
    return try #require(image.representation(using: .png, properties: [:]))
}
#else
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
#endif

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

/// Leaves the body open until the test supplies more bytes or ends it.
private struct ControlledImageBody: RemoteImageTransport {
    let response: HTTPURLResponse
    let body: AsyncThrowingStream<Data, any Error>

    func open(_ request: URLRequest, trackers: TrackerHosts) async throws
        -> (response: URLResponse, body: AsyncThrowingStream<Data, any Error>) {
        (response, body)
    }
}

private final class RecordingImageSchemeTask: NSObject, WKURLSchemeTask {
    let request: URLRequest
    private(set) var response: URLResponse?
    private(set) var data = Data()
    private(set) var error: (any Error)?
    private(set) var finished = false

    init(url: URL) { request = URLRequest(url: url) }

    func didReceive(_ response: URLResponse) { self.response = response }
    func didReceive(_ data: Data) { self.data.append(data) }
    func didFinish() { finished = true }
    func didFailWithError(_ error: any Error) { self.error = error }
}

/// Serves the same image for every approved URL, in place of the network, and keeps the URLs it was asked for.
private final class ServedImages: RemoteImageFetching {
    private let bytes: Data
    private let log = Mutex<[URL]>([])
    private let offline: Bool

    init(_ bytes: Data, offline: Bool = false) {
        self.bytes = bytes
        self.offline = offline
    }

    var asked: [URL] { log.withLock { $0 } }

    func image(at url: URL, trackers: TrackerHosts,
               receive: @MainActor @Sendable (RemoteImagePart) throws -> Void) async throws
        -> (data: Data, mimeType: String) {
        log.withLock { $0.append(url) }
        if offline { throw URLError(.notConnectedToInternet) }
        try await receive(.response(mimeType: "image/png", expectedLength: bytes.count))
        try await receive(.data(bytes))
        return (bytes, "image/png")
    }
}

/// Holds every fetch until `answer()`, then serves the same image for each, and counts how many ran at once.
private final class HeldImages: RemoteImageFetching {
    private let bytes: Data
    private let state = Mutex<(asked: [URL], open: Int, most: Int, answered: Bool,
                               waiting: [CheckedContinuation<Void, Never>])>(([], 0, 0, false, []))

    init(_ bytes: Data) {
        self.bytes = bytes
    }

    var asked: [URL] { state.withLock { $0.asked } }
    var started: Int { state.withLock { $0.asked.count } }
    var most: Int { state.withLock { $0.most } }

    func answerNext() {
        let waiting = state.withLock { $0.waiting.isEmpty ? nil : $0.waiting.removeFirst() }
        waiting?.resume()
    }

    /// Lets every held fetch, and every later one, answer.
    func answer() {
        let waiting = state.withLock { state in
            state.answered = true
            defer { state.waiting = [] }
            return state.waiting
        }
        waiting.forEach { $0.resume() }
    }

    func image(at url: URL, trackers: TrackerHosts,
               receive: @MainActor @Sendable (RemoteImagePart) throws -> Void) async throws
        -> (data: Data, mimeType: String) {
        await withCheckedContinuation { (wait: CheckedContinuation<Void, Never>) in
            let answered = state.withLock { state in
                state.asked.append(url)
                state.open += 1
                state.most = max(state.most, state.open)
                if !state.answered { state.waiting.append(wait) }
                return state.answered
            }
            if answered { wait.resume() }
        }
        state.withLock { $0.open -= 1 }
        try await receive(.response(mimeType: "image/png", expectedLength: bytes.count))
        try await receive(.data(bytes))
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

    /// Whether the fixture's `t` paragraph reads `text` within `tries` tenths of a second, read every hundredth, so
    /// it returns as soon as it does.
    fileprivate func shows(_ text: String, tries: Int = 100) async -> Bool {
        let deadline = ContinuousClock.now + .milliseconds(100 * tries)
        repeat {
            let value = try? await evaluateJavaScript(MailWebPageTests.text, in: nil, contentWorld: .defaultClient)
            if value as? String == text { return true }
            try? await Task.sleep(for: .milliseconds(10))
        } while ContinuousClock.now < deadline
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

    /// Whether the page has measured and fitted itself, with no measurement under way and no fit owed, within 30
    /// seconds: what the fixed settle times waited for (decision 0176). Proves nothing about what comes later; a test
    /// that shows the page stays settled still waits out its time after this.
    fileprivate func settles() async -> Bool { await eventually { !isMeasuring } }
}

/// Whether `condition` holds within 30 seconds, checked every hundredth of a second, so it returns as soon as it does.
/// The limit is long for a loaded 3-core runner and costs nothing when the condition holds sooner.
@MainActor
private func eventually(_ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(30)
    while ContinuousClock.now < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}
