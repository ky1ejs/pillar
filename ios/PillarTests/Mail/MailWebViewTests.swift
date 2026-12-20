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

    /// The `<meta>` tags WebKit reads as a viewport: those its parser reads as tags, named `viewport`.
    private func viewportTags(in html: String) -> Int {
        var scanner = TagScanner(html)
        var count = 0
        while let tag = scanner.next() {
            if !tag.isEnd, tag.name == "meta",
               tag.value("name")?.trimmingCharacters(in: .whitespaces).lowercased() == "viewport" { count += 1 }
        }
        return count
    }

    /// The mail's own viewport tags are made inert, so the app's `width=device-width` wins (decisions 0060 and
    /// 0066): their `name` is renamed, and the tag stays where it was.
    @Test func theMailsOwnViewportIsTakenOut() {
        let tags = [
            (#"<meta name="viewport" content="width=600">"#, #"<meta data-pillar-name="viewport" content="width=600">"#),
            (#"<META NAME='Viewport' CONTENT='width=900'>"#, #"<META data-pillar-name='Viewport' CONTENT='width=900'>"#),
            (#"<meta content="width=600" name=viewport />"#, #"<meta content="width=600" data-pillar-name=viewport />"#),
            (#"<meta content="a>b" name=" viewport ">"#, #"<meta content="a>b" data-pillar-name=" viewport ">"#),
            (#"<meta name="&#118;iewport" content="width=600">"#,
             #"<meta data-pillar-name="&#118;iewport" content="width=600">"#),
        ]
        for (tag, inert) in tags {
            #expect(MailHTML.withoutViewport("<head>\(tag)</head><p>Hi</p>") == "<head>\(inert)</head><p>Hi</p>",
                    "\(tag)")
            let document = MailHTML.document("<head>\(tag)</head><p>Hi</p>", trackers: none)
            #expect(viewportTags(in: document) == 1, "\(document)")
        }
        let kept = #"<meta name="viewportish"><meta content="name=viewport" name="author"><p>viewport</p>"#
            + #"<!-- <meta name="viewport"> --><title><meta name="viewport"></title>"#
        #expect(MailHTML.withoutViewport(kept) == kept)
    }

    /// PILLAR-153: a commented-out `<meta` with an unclosed quote ends with its comment, as WebKit reads it, so the
    /// real viewport tag after it is still found. On main the quote ran on and the mail's `width=600` stayed.
    @Test func aCommentedOutTagCantHideTheViewport() {
        let html = #"<head><!-- <meta content="x --><meta name="viewport" content="width=600"></head><p>Hi</p>"#
        #expect(MailHTML.withoutViewport(html)
            == #"<head><!-- <meta content="x --><meta data-pillar-name="viewport" content="width=600"></head><p>Hi</p>"#)
        #expect(viewportTags(in: MailHTML.document(html, trackers: none)) == 1)
    }

    /// PILLAR-153: the strip reads Unicode scalars, as WebKit's parser reads code points. A combining mark after a
    /// closing `"` neither keeps the quote open nor hides the `name` after it, and one after a tag's `>` doesn't
    /// stretch the tag over the markup that follows.
    @Test func aCombiningMarkCantHideTheViewport() {
        let afterQuote = "<head><meta content=\"a\"\u{301} name=\"viewport\"></head><p>Hi</p>"
        #expect(MailHTML.withoutViewport(afterQuote)
            == "<head><meta content=\"a\"\u{301} data-pillar-name=\"viewport\"></head><p>Hi</p>")
        let afterEnd = "<head><meta name=\"viewport\" content=\"width=600\">\u{301}</head><p>Hi</p>"
        #expect(MailHTML.withoutViewport(afterEnd)
            == "<head><meta data-pillar-name=\"viewport\" content=\"width=600\">\u{301}</head><p>Hi</p>")
        for html in [afterQuote, afterEnd] {
            #expect(viewportTags(in: MailHTML.document(html, trackers: none)) == 1, "\(html)")
        }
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

    /// FR-25: the viewport pass can't join the halves of a tag into a pixel the filter never read. It cuts
    /// nothing, and `<im<meta` is one tag named `im<meta` to HTML, not a `<meta>`, so the markup stays as it was and
    /// holds no `<img>`: what follows it is text.
    @Test func aViewportTagSplicedIntoAnImgDoesNotHideAPixel() {
        let mail = #"<im<meta name="viewport">g src="https://a.example.com/p.gif" width="1" height="1">"#
        let document = MailHTML.document(mail, trackers: none)
        #expect(document.hasSuffix(mail), "\(document)")
        var scanner = TagScanner(document)
        while let tag = scanner.next() {
            #expect(tag.name != "img", "\(document)")
        }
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

    /// FR-25, PILLAR-153: markup that ends a raw text element or a script where WebKit ends it, not where a naive
    /// scan does, hides no declared pixel. `</titlex>` doesn't end a `<title>`, and a `</script>` inside a
    /// double-escaped script doesn't end the script, so each pixel after them is markup, which the filter now reads.
    /// On main both made a connection. The real image beside them shows the page loads images.
    @Test func splicedRawTextHidesNoPixel() async throws {
        let title = try await PixelListener(), script = try await PixelListener(), real = try await PixelListener()
        let all = [title, script, real]
        defer { all.forEach { $0.stop() } }
        func pixel(_ listener: PixelListener) -> String {
            "<img src=\"https://127.0.0.1:\(listener.port)/p.gif\" width=\"1\" height=\"1\">"
        }
        let html = "<p id=\"t\">Hello</p>"
            + "<title></titlex><script></title>\(pixel(title))</script>"
            + "<script><!--<script></script><style></script>\(pixel(script))</style>"
            + "<img src=\"https://127.0.0.1:\(real.port)/real.png\" width=\"120\" height=\"40\">"
        let host = try Host()
        defer { host.close() }
        let page = MailWebPage(open: { _ in }, trackers: TrackerHosts([]))
        host.show(page.webView)
        let loading = Task { try await page.load(html) }
        #expect(await page.shows("Hello"), "The mail didn't show")
        #expect(await eventually { real.connections > 0 }, "The real image made no connection")
        // Both pixels are elements WebKit parsed, so a connection would be theirs to make.
        #expect(try await page.evaluate("String(document.querySelectorAll('img').length)") == "3")
        try await Task.sleep(for: .seconds(2))
        #expect(title.connections == 0, "The pixel after </titlex> made \(title.connections) connection(s)")
        #expect(script.connections == 0, "The pixel after the double-escaped script made \(script.connections)")
        all.forEach { $0.stop() }
        _ = await loading.result
    }

    /// PILLAR-153: `TagScanner` reads the markup as WebKit's parser does. For each fixture, the `<img>` and
    /// `<image>` start tags the scanner finds are the image elements WebKit builds, and the viewport tags the strip
    /// leaves are the ones WebKit reads: the app's own, and no other. The fixtures cover raw text and RCDATA end
    /// tags, script data's escapes, bogus comments, CDATA, `<svg>` and `<math>` with their integration points, the
    /// tags that break out of them and the end tags that close them, and `<select>`, `<table>` and `<noscript>`
    /// (content JavaScript is off, so its content is markup).
    @Test func theScannerReadsTheMarkupAsWebKitDoes() async throws {
        let fixtures = [
            "<noscript><img id=a></noscript>",
            "<select><img id=b></select>",
            "<select><svg><style><img id=c></style></svg></select>",
            "<title></titlex><script></title><img id=d></script>",
            "<script><!--<script></script><style></script><img id=e></style>",
            "<svg><style><img id=f></style></svg>",
            "<math><style><!--</style><img id=g>-->",
            "</ <style><img id=h></style>",
            "<svg><foreignObject><style><!--</style><img id=i>-->",
            "<select><svg></select><style><!--</style><img id=j>-->",
            "<b><div><svg></b><style><!--</style><img id=k>-->",
            "<svg><![CDATA[<img id=l>]]>",
            "<select><svg><style><!--</style></select><img id=m>-->",
            "<select><math><mi><style><!--</style></select><img id=n>-->",
            "<p><svg></p><style><!--</style><img id=o>-->",
            "<table><svg><style><!--</style><img id=p>-->",
            "<svg><title><style><!--</style><img id=q>-->",
            "<math><annotation-xml encoding=text/html><style><!--</style><img id=r>-->",
            "<math><annotation-xml><style><!--</style><img id=s>-->",
            "<svg><desc><div></div><style><!--</style><img id=t>-->",
            "<span><svg></span><style><!--</style><img id=u>-->",
            "<div><span><svg></div><style><!--</style><img id=v>-->",
            "<select><option><svg><style><!--</style><img id=w>-->",
            "<svg><font color=red><style><!--</style><img id=x>-->",
            "<svg><font><style><!--</style><img id=y>-->",
            "<iframe><img id=z1></iframe><noframes><img id=z2></noframes><noembed><img id=z3></noembed><img id=z4>",
            "<script><!--<script>--></script><title></script><img id=s1></title><img id=s2>",
            "<script><!--<SCRIPT\n></SCRIPT ><xmp></script><img id=s3>",
            "<textarea></textarea\u{301}><xmp></textarea><img id=s4></xmp>",
            "<svg><title></svg><img id=f1></title>",
            "<svg><g><xmp></g></svg><img id=f2></xmp>",
            "<svg><script></svg><img id=f3></script>",
            "<svg/><style><!--</style><img id=f4>-->",
            "<svg><image id=f5 width=1 height=1/><title><style><!--</style><img id=f6>-->",
            "<math><mi><mglyph><style><!--</style><img id=f7>-->",
            "<math><annotation-xml><svg><style><!--</style><img id=f8>-->",
            "<li><svg><li><style><!--</style><img id=f9>-->",
            "<dd><dt><svg></dd><style><!--</style><img id=g1>-->",
            "<table><tr><td><svg></tr><style><!--</style><img id=g2>-->",
            "<a><svg><a><style><!--</style><img id=g3>-->",
            "<b><svg><foreignObject><div></b><style><!--</style><img id=g4>-->",
            "<!--><img id=c1><!-- --!><img id=c2>--><!---><img id=c3>",
            "<img id=cut width=1",
            #"<!-- <meta content="x --><meta name="viewport" content="width=600"><img id=v1>"#,
            "<meta content=\"a\"\u{301} name=\"viewport\"><img id=v2>",
            "<meta name=\"viewport\" content=\"width=600\">\u{301}<img id=v3>",
            "<svg><style><meta name=viewport content=width=600></style></svg><img id=v4>",
            #"<im<meta name="viewport">g src="https://a.example.com/p.gif" width="1" height="1"><img id=v5>"#,
        ]
        let host = try Host()
        defer { host.close() }
        for fixture in fixtures {
            var scanner = TagScanner(fixture)
            var scanned: [String] = []
            while let tag = scanner.next() {
                if !tag.isEnd, tag.name == "img" || tag.name == "image" { scanned.append(tag.value("id") ?? "") }
            }
            let page = MailWebPage(open: { _ in }, trackers: TrackerHosts([]))
            host.show(page.webView)
            try await page.load(fixture)
            let parsed = try await page.evaluate(
                "Array.from(document.querySelectorAll('img, image')).map(e => e.id).join(',')")
            #expect(parsed == scanned.joined(separator: ","), "\(fixture)")
            let viewports = try await page.evaluate(
                #"String(document.querySelectorAll('meta[name="viewport" i]').length)"#)
            #expect(viewports == "1", "\(fixture): \(viewports) viewport tags")
            page.webView.removeFromSuperview()
        }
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

/// A window of its own in the test host's scene, as wide as a phone, for web views to load in.
@MainActor
private final class Counter {
    var count = 0
    var texts: [String] = []
}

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
