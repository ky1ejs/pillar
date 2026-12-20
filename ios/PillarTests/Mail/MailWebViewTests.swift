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
    private let none = TrackerHosts([])

    @Test func thePolicyComesBeforeTheMail() throws {
        let document = MailHTML.document("<p>Hi</p>", trackers: none)
        let policy = try #require(document.range(of: "Content-Security-Policy"))
        let mail = try #require(document.range(of: "<p>Hi</p>"))
        #expect(policy.lowerBound < mail.lowerBound)
        #expect(document.hasSuffix("<p>Hi</p>"))
    }

    @Test func aDoctypeStaysFirst() {
        let document = MailHTML.document("\n  <!DOCTYPE html><html><body>Hi</body></html>", trackers: none)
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
            let document = MailHTML.document(prolog + mail, trackers: none)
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
            let document = MailHTML.document(mail, trackers: none)
            #expect(document.hasPrefix(#"<meta http-equiv="Content-Security-Policy""#), "\(mail)")
            #expect(document.hasSuffix(mail), "\(mail)")
        }
    }

    /// The mail's own viewport tags are taken out, so the app's `width=device-width` wins (decision 0060).
    @Test func theMailsOwnViewportIsTakenOut() {
        let tags = [
            #"<meta name="viewport" content="width=600">"#, #"<META NAME='Viewport' CONTENT='width=900'>"#,
            #"<meta content="width=600" name=viewport />"#, #"<meta content="a>b" name=" viewport ">"#,
        ]
        for tag in tags {
            #expect(MailHTML.withoutViewport("<head>\(tag)</head><p>Hi</p>") == "<head></head><p>Hi</p>", "\(tag)")
            let document = MailHTML.document("<head>\(tag)</head><p>Hi</p>", trackers: none)
            #expect(document.components(separatedBy: "name=\"viewport\"").count == 2, "\(document)")
        }
        let kept = #"<meta name="viewportish"><meta content="name=viewport" name="author"><p>viewport</p>"#
        #expect(MailHTML.withoutViewport(kept) == kept)
    }

    /// A crafted mail can't freeze the app on open: 128 KB of `<meta` with no `>` is stripped in linear time.
    @Test func craftedMetaTagsTakeLinearTime() {
        let crafted = String(repeating: "<meta a ", count: 16_000) + "viewport"
        let time = ContinuousClock().measure { #expect(MailHTML.document(crafted, trackers: none).hasSuffix(crafted)) }
        #expect(time < .milliseconds(500), "\(time)")
    }

    /// FR-25, FR-26: the one policy every mail gets. No script, frame, form or base URL; nothing remote but
    /// images, and those over https only.
    @Test func thePolicyAllowsNoScriptAndOnlyHTTPSImages() {
        #expect(MailHTML.contentSecurityPolicy == "default-src 'none'; style-src 'unsafe-inline'; "
            + "img-src data: cid: https:; font-src data:; media-src data:; form-action 'none'; base-uri 'none'")
    }

    /// FR-25: image requests send no referrer.
    @Test func theHeadSendsNoReferrer() throws {
        let document = MailHTML.document("<p>Hi</p>", trackers: none)
        let referrer = try #require(document.range(of: #"<meta name="referrer" content="no-referrer">"#))
        let mail = try #require(document.range(of: "<p>Hi</p>"))
        #expect(referrer.lowerBound < mail.lowerBound)
    }

    /// FR-25: the document the web view loads has its likely tracking pixels already out of loading.
    @Test func theDocumentHasItsPixelsTakenOut() {
        let document = MailHTML.document(
            #"<img src="https://a.example.com/p.gif" width="1" height="1"><img src="https://a.example.com/r.png">"#,
            trackers: none)
        #expect(document.contains(#"data-pillar-src="https://a.example.com/p.gif""#))
        #expect(document.contains(#"<img src="https://a.example.com/r.png">"#))
    }

    /// FR-25: cutting the mail's viewport tag can't join the halves of a tag into a pixel the filter never read.
    @Test func aViewportTagSplicedIntoAnImgDoesNotHideAPixel() {
        let document = MailHTML.document(
            #"<im<meta name="viewport">g src="https://a.example.com/p.gif" width="1" height="1">"#, trackers: none)
        #expect(!document.contains(#" src="https://a.example.com/p.gif""#), "\(document)")
    }

    /// The rule list: everything with an authority blocked, https images let through, then each tracker host and
    /// its subdomains blocked again.
    @Test func theRulesBlockTrackersAfterLettingHTTPSImagesThrough() throws {
        let json = MailHTML.rules(trackers: TrackerHosts(["t.example.com", "pixel.example"]))
        let rules = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: Any]])
        let filters = rules.map { ($0["trigger"] as? [String: Any])?["url-filter"] as? String }
        let actions = rules.map { ($0["action"] as? [String: Any])?["type"] as? String }
        #expect(filters == ["^[a-z0-9+.-]+://", "^https://", #"^[a-z0-9+.-]+://([^/]*[.@])?t\.example\.com\.?[:/]"#,
                            #"^[a-z0-9+.-]+://([^/]*[.@])?pixel\.example\.?[:/]"#])
        #expect(actions == ["block", "ignore-previous-rules", "block", "block"])
        #expect((rules[1]["trigger"] as? [String: Any])?["resource-type"] as? [String] == ["image"])
    }

    /// The patterns mean what they say, read as the regular expressions WebKit reads them as.
    @Test func aTrackerPatternMatchesTheHostAndItsSubdomainsOnly() throws {
        let json = MailHTML.rules(trackers: TrackerHosts(["t.example.com"]))
        let rules = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: Any]])
        let pattern = try #require((rules[2]["trigger"] as? [String: Any])?["url-filter"] as? String)
        let regex = try NSRegularExpression(pattern: pattern, options: .caseInsensitive)
        func matches(_ url: String) -> Bool {
            regex.firstMatch(in: url, range: NSRange(url.startIndex..., in: url)) != nil
        }
        for url in ["https://t.example.com/o.gif", "http://t.example.com:8443/o", "https://a.b.t.example.com/",
                    "https://user@t.example.com/", "HTTPS://T.EXAMPLE.COM/o", "https://t.example.com./o.gif",
                    "https://a.t.example.com.:8443/o", "HTTPS://T.EXAMPLE.COM./o"] {
            #expect(matches(url), "\(url)")
        }
        for url in ["https://nott.example.com/", "https://t.example.com.evil.example/", "https://example.com/t.example.com/",
                    "https://www.example.com/?u=t.example.com/"] {
            #expect(!matches(url), "\(url)")
        }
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
        let kinds = ["img", "srcset", "picture", "style", "background"]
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

    /// The view is as tall as the page however the mail ends: in text after a block, in a line break, in an inline
    /// element, in a block whose margin collapses with the body's, or in an element that makes no box after one.
    @Test(arguments: ["<p>One</p>Trailing text", "Hi<br>there", "<p>One</p><span>Inline</span>",
                      "<p>One</p><p>Two</p>", "<p>One</p>Trailing text<!-- end -->\n",
                      #"<p>One</p><div style="display:none">x</div>"#, "<p>One</p><style>p{color:#333}</style>"])
    func theWebViewIsAsTallAsAMailEndingIn(html: String) async throws {
        let host = try Host()
        defer { host.close() }
        let page = MailWebPage(open: { _ in })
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
    private static func reference(_ html: String, in host: Host) async throws -> Layout {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: .zero, configuration: configuration)
        host.show(webView)
        webView.loadHTMLString(html, baseURL: nil)
        for _ in 0..<100 where webView.isLoading { try await Task.sleep(for: .milliseconds(100)) }
        return try await layout(of: webView)
    }

    /// FR-27: mail 17 keeps its sender's spacing. Its paragraphs are as far apart as its `<style>` says, its
    /// content cell has the padding it sets, its footer's paragraphs keep WebKit's own margins, and each gap is the
    /// one an ordinary web view lays the same markup out with. The comment before its doctype doesn't put it in
    /// quirks mode, which collapses a cell's first and last paragraph margins and the space under an inline image.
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

    /// FR-27: a mail that sets no margin of its own on its body keeps WebKit's 8 pixels, as an ordinary web view
    /// shows it; the app sets none.
    @Test func aMailsBodyKeepsWebKitsMargin() async throws {
        let host = try Host()
        defer { host.close() }
        let page = MailWebPage(open: { _ in })
        host.show(page.webView)
        try await page.load(OddMail.plainNotification)
        let app = try await Self.layout(of: page.webView)
        let safari = try await Self.reference(OddMail.plainNotification, in: host)
        #expect(app.bodyMargin == "8px" && safari.bodyMargin == "8px")
        #expect(abs(app.box("first").left - 8) < 0.5, "\(app.boxes)")
        #expect(abs(app.gap("first", "second") - safari.gap("first", "second")) < 0.5, "\(app.boxes)")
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
        try await Task.sleep(for: .milliseconds(500))
        let before = try await Self.layout(of: page.webView)
        let heightBefore = heights.last
        #expect(page.webView.isLoading, "The image wasn't held, so this tested nothing")
        await cache.release()
        _ = await loading.result
        try await Task.sleep(for: .milliseconds(300))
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

    /// FR-27: a mail that sets no font shows in the system font, and one that sets its own keeps it: mail 18 as it
    /// is and with a `<style>` setting Georgia on its body, and mail 17's Helvetica on its paragraphs.
    @Test func aMailWithNoFontShowsInTheSystemFont() async throws {
        let host = try Host()
        defer { host.close() }
        let page = MailWebPage(open: { _ in })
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

    /// FR-27: a link with no colour of its own takes the app's tint (`AccentColor`, brass); one its sender coloured,
    /// inline or from its `<style>`, keeps that colour.
    @Test func linksTakeTheAppsTintUnlessTheMailColoursThem() async throws {
        let host = try Host()
        defer { host.close() }
        let page = MailWebPage(open: { _ in })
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
