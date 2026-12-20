import Foundation
import Testing
@testable import Pillar

/// FR-25: which of a mail's remote images are likely tracking pixels, decided from the markup alone
/// (`RemoteImages`), and the tracker host list (`TrackerHosts`). Fixtures on example.com; none is loaded.
struct RemoteImagesTests {
    private let trackers = TrackerHosts(["tracker.example", "t.example.com"])

    /// Whether the first `<img>` in `markup` is a likely tracking pixel.
    private func isPixel(_ markup: String) throws -> Bool {
        var scanner = TagScanner(markup)
        while let tag = scanner.next() {
            if tag.name == "img", !tag.isEnd { return RemoteImages.isLikelyPixel(tag.attributes, trackers: trackers) }
        }
        Issue.record("No <img> in \(markup)")
        return false
    }

    private let src = #"src="https://www.example.com/i.png""#

    // MARK: Declared tiny

    @Test(arguments: [
        #"width="1" height="1""#, #"width="0" height="0""#, #"width=1 height=1"#, #"width='1' height='1'"#,
        #"WIDTH="1" HEIGHT="1""#, #"width="1px" height="1px""#, #"width="1""#, #"height="0""#,
        #"style="width:1px;height:1px""#, #"style="WIDTH: 1PX; Height: 0""#, #"style="max-width:1px""#,
        #"style="width:1px !important; height:1px""#, #"width="600" style="max-width:1px""#,
        #"width="0" height="0" style="border:0""#, #"width=" 1 " height="1""#,
    ])
    func declaredTinyIsAPixel(size: String) throws {
        #expect(try isPixel("<img \(src) \(size)>"), "\(size)")
    }

    @Test(arguments: [
        #"width="2" height="2""#, #"width="600" height="1""#, #"width="1" height="600""#, "",
        #"width="100%" height="1%""#, #"style="width:1em;height:1em""#,
        #"style="width:2px;height:1px""#, #"width="10""#, #"style="max-height:300px""#,
    ])
    func anythingElseIsNot(size: String) throws {
        #expect(try !isPixel("<img \(src) \(size)>"), "\(size)")
    }

    // MARK: Hidden

    @Test(arguments: [
        "hidden", #"hidden="hidden""#, "HIDDEN", #"style="display:none""#, #"style="DISPLAY: NONE !important""#,
        #"style="visibility:hidden""#, #"style="opacity:0""#, #"style="opacity: 0.0""#, #"style='opacity:0%'"#,
        #"style="color:red; display : none ;""#,
    ])
    func hiddenIsAPixel(attribute: String) throws {
        #expect(try isPixel(#"<img \#(src) width="300" height="100" \#(attribute)>"#), "\(attribute)")
    }

    @Test(arguments: [
        #"style="opacity:0.5""#, #"style="display:block""#, #"style="visibility:visible""#, #"data-hidden="1""#,
        #"style="opacity:1""#, #"alt="hidden""#,
    ])
    func visibleIsNot(attribute: String) throws {
        #expect(try !isPixel(#"<img \#(src) width="300" height="100" \#(attribute)>"#), "\(attribute)")
    }

    // MARK: Tracker hosts

    @Test(arguments: [
        "https://tracker.example/o.gif", "https://open.tracker.example/o.gif", "http://TRACKER.EXAMPLE/o.gif",
        "https://a.b.t.example.com/o", "//tracker.example/o", "https://user@tracker.example:8443/o",
        "https://tracker.example./o", "https://tracker&#46;example/o", "https://trac\nker.example/o",
    ])
    func aListedHostOrItsSubdomainIsAPixel(url: String) throws {
        #expect(try isPixel(#"<img src="\#(url)" width="600" height="200">"#), "\(url)")
        // A srcset ends a URL at whitespace, so a URL broken by a newline isn't one there.
        if !url.contains("\n") {
            #expect(try isPixel(#"<img srcset="https://www.example.com/a.png 1x, \#(url) 2x">"#), "\(url) in srcset")
        }
    }

    @Test(arguments: [
        "https://nottracker.example/o.gif", "https://tracker.example.evil.example/o", "https://example.com/t.example.com",
        "https://www.example.com/?u=tracker.example", "https://example.com/o.png", "cid:logo@example.com",
        "data:image/gif;base64,R0lGOD", "https://ttracker.example/o",
    ])
    func anyOtherHostIsNot(url: String) throws {
        #expect(try !isPixel(#"<img src="\#(url)" width="600" height="200">"#), "\(url)")
    }

    @Test func hostsAreReadAsABrowserReadsThem() {
        #expect(RemoteImages.host(of: "https://Mail.Example.com:443/a") == "mail.example.com")
        #expect(RemoteImages.host(of: " //cdn.example.com/a") == "cdn.example.com")
        #expect(RemoteImages.host(of: #"https:\\cdn.example.com\a"#) == "cdn.example.com")
        #expect(RemoteImages.host(of: "https://a:b@cdn.example.com/") == "cdn.example.com")
        #expect(RemoteImages.host(of: "/relative.png") == nil)
        #expect(RemoteImages.host(of: "cid:x@example.com") == nil)
    }

    // MARK: The filter

    @Test func aPixelIsTakenOutOfLoadingAndShowsNothing() {
        let html = #"<p>Hi</p><img src="https://www.example.com/o.gif" width="1" height="1" alt="Open"><p>Bye</p>"#
        let filtered = RemoteImages.filter(html, trackers: trackers)
        #expect(filtered == #"<p>Hi</p><img data-pillar-src="https://www.example.com/o.gif" width="1" height="1" "#
            + #"data-pillar-alt="Open" alt=""><p>Bye</p>"#)
    }

    @Test func aRealImageIsLeftAlone() {
        let html = #"<img src="https://www.example.com/logo.png" width="160" height="48" alt="Logo"/>"#
        #expect(RemoteImages.filter(html, trackers: trackers) == html)
    }

    @Test func aSelfClosingPixelStaysSelfClosing() {
        let html = #"<IMG SRC='https://tracker.example/o.gif' width=600 />"#
        #expect(RemoteImages.filter(html, trackers: trackers)
            == #"<IMG data-pillar-src='https://tracker.example/o.gif' width=600  alt=""/>"#)
    }

    /// A picture whose `<img>` is a pixel loses its sources too; a source at a tracker host is taken out whatever
    /// the `<img>` is.
    @Test func aPictureFollowsItsImage() {
        let pixel = #"<picture><source srcset="https://www.example.com/a.gif"><img width="1" height="1"></picture>"#
        let filtered = RemoteImages.filter(pixel, trackers: trackers)
        #expect(!filtered.contains(" srcset="), "\(filtered)")
        let tracked = #"<picture><source srcset="https://t.example.com/a.png"><img alt="x"></picture>"#
        #expect(!RemoteImages.filter(tracked, trackers: trackers).contains(" srcset="))
        let real = #"<picture><source srcset="https://www.example.com/a.png"><img alt="x"></picture>"#
        #expect(RemoteImages.filter(real, trackers: trackers) == real)
    }

    @Test func linksAndPostersNeverLoad() {
        let html = #"<link rel="preload" as="image" href="https://www.example.com/p.png"><video poster="https://www.example.com/v.png"></video>"#
        #expect(RemoteImages.filter(html, trackers: trackers)
            == #"<link rel="preload" as="image" data-pillar-href="https://www.example.com/p.png">"#
            + #"<video data-pillar-poster="https://www.example.com/v.png"></video>"#)
    }

    /// Markup that isn't a tag is left as it is: an `<img>` in a comment, a script, a style or a title.
    @Test func onlyRealTagsAreRead() {
        let html = """
            <!-- <img src="https://www.example.com/o.gif" width="1" height="1"> -->\
            <script>var s = '<img src="x" width="1" height="1">';</script>\
            <style>/* <img width=1 height=1> */ p { color: red }</style>\
            <title><img width=1 height=1></title>\
            <p>1 < 2 and a <b>bold</b> word</p>
            """
        #expect(RemoteImages.filter(html, trackers: trackers) == html)
    }

    /// FR-25: markup an HTML parser reads as a tag is read as one here too. Comments end where HTML ends them
    /// (`<!-->`, `<!--->`, `--!>`), a combining mark after `<`, `"` or `>` hides nothing (HTML reads code points, not
    /// grapheme clusters), and U+00A0 doesn't separate attributes.
    @Test(arguments: [
        "<!--><PIXEL><!-- -->",
        "<!---><PIXEL>",
        "<!-- x --!><PIXEL>",
        "<p title=\"a\"\u{301}><PIXEL><p title=\"b\">",
        "<p>\u{301}<PIXEL>",
        "<p>a</p><\u{301}<PIXEL>",
    ])
    func tagsAnHTMLParserReadsAreRead(markup: String) {
        let pixel = #"<img src="https://www.example.com/p.gif" width="1" height="1">"#
        let filtered = RemoteImages.filter(markup.replacingOccurrences(of: "<PIXEL>", with: pixel), trackers: trackers)
        #expect(filtered.contains(#"data-pillar-src="https://www.example.com/p.gif""#), "\(filtered)")
        #expect(!filtered.contains(" src="), "\(filtered)")
    }

    // MARK: Raw text, script data and foreign content, as WebKit reads them (decision 0066)

    private let pixel = #"<img src="https://www.example.com/p.gif" width="1" height="1">"#
    private let link = #"<link rel="preload" as="image" href="https://www.example.com/l.png">"#

    /// Whether `markup`, with `<PIXEL>` and `<LINK>` put in, comes out of the filter with them unable to load.
    private func filtersEverything(_ markup: String) -> Bool {
        let filtered = RemoteImages.filter(
            markup.replacingOccurrences(of: "<PIXEL>", with: pixel).replacingOccurrences(of: "<LINK>", with: link),
            trackers: trackers)
        return !filtered.contains(" src=") && !filtered.contains(" href=")
    }

    /// FR-25, PILLAR-153: the text of `<title>`, `<style>` and the other raw text elements ends only at an end tag
    /// of exactly their name, then whitespace, `/` or `>`: `</titlex>` doesn't end a `<title>`, so the `<script>`
    /// after it is text, and the `</title>` inside that ends the title. A real WKWebView loaded the first case's
    /// pixel on main.
    @Test(arguments: [
        "<title></titlex><script></title><PIXEL></script>",
        "<style></stylex><title></style><PIXEL></title>",
        "<textarea></textarea\u{301}><xmp></textarea><PIXEL></xmp>",
        "<TITLE></TITLE2><iframe></Title\t><PIXEL></iframe>",
    ])
    func rawTextEndsOnlyAtItsOwnEndTag(markup: String) {
        #expect(filtersEverything(markup), "\(markup)")
    }

    /// FR-25, PILLAR-153: a `<script>`'s text follows HTML's script data states. `<!--` escapes it, a `<script>`
    /// inside that double-escapes it, and there `</script>` only ends the double escape, so the `<style>` after it
    /// is still script and the next `</script>` ends the script. A real WKWebView loaded the first case's pixel on
    /// main.
    @Test(arguments: [
        "<script><!--<script></script><style></script><PIXEL></style>",
        "<script><!--<SCRIPT\n></SCRIPT ><xmp></script><PIXEL>",
        "<script><!-- <script/></script><textarea></script><PIXEL>",
    ])
    func scriptTextIsReadAsHTMLReadsIt(markup: String) {
        #expect(filtersEverything(markup), "\(markup)")
    }

    /// The other side of the script data states: what they make text stays as it is. A `-->` ends either escape,
    /// so the `</script>` after it ends the script, and the `<title>` after that is text to its own end tag.
    @Test func scriptTextIsLeftAlone() {
        for markup in [
            "<script><!--<script>-->var a = '<img width=1 height=1>';</script>",
            "<script><!--<script></script><img width=1 height=1></script>",
            "<script><!--<script>--></script><title></script><img width=1 height=1></title>",
        ] {
            #expect(RemoteImages.filter(markup, trackers: trackers) == markup, "\(markup)")
        }
    }

    /// FR-25, PILLAR-153: inside `<svg>` or `<math>`, `<style>`, `<title>` and the like are markup, not text, so
    /// a pixel or a `<link>` placed inside them, which breaks out to HTML, is read. A real WKWebView loaded them on
    /// main.
    @Test(arguments: [
        "<svg><style><PIXEL></style></svg>",
        "<math><style><PIXEL></style></math>",
        "<svg><title></svg><LINK></title>",
        "<math><mrow><textarea><PIXEL></textarea></mrow></math>",
        "<svg><g><xmp></g></svg><LINK></xmp>",
        "<svg><script></svg><PIXEL></script>",
        // `<font>` with `color` breaks out; the `<style>` after it is HTML's again, and so is its text.
        "<svg><font color=red><style>x</style><PIXEL>",
    ])
    func foreignContentIsMarkup(markup: String) {
        #expect(filtersEverything(markup), "\(markup)")
    }

    /// Where HTML's rules hold inside foreign content, raw text is text again: at an HTML integration point
    /// (`<foreignObject>`, `<desc>`, SVG's `<title>`, `<annotation-xml encoding="text/html">`), a MathML text
    /// integration point (`<mi>`), and once the `<svg>` or `<math>` is closed, by its own end tag or by an HTML
    /// element's. What is text there is left alone, and what follows is read.
    @Test(arguments: [
        "<svg><foreignObject><style><!--</style><PIXEL>-->",
        "<svg><desc><div></div><title><!--</title><PIXEL>-->",
        "<svg><title><style><!--</style><PIXEL>-->",
        #"<math><annotation-xml encoding="TEXT/HTML"><style><!--</style><PIXEL>-->"#,
        "<math><mi><style><!--</style><PIXEL>-->",
        "<svg></svg><style><!--</style><PIXEL>-->",
        "<svg/><style><!--</style><PIXEL>-->",
        "<div><span><svg><g></div><style><!--</style><PIXEL>-->",
        "<p><svg></p><style><!--</style><PIXEL>-->",
        "<b><div><svg></b><style><!--</style><PIXEL>-->",
        "<select><svg></select><style><!--</style><PIXEL>-->",
    ])
    func rawTextIsTextAgainInHTMLContent(markup: String) {
        #expect(filtersEverything(markup), "\(markup)")
    }

    /// Text inside foreign content stays text: a comment in an SVG `<style>`, a CDATA section, and an
    /// `<annotation-xml>` with no HTML encoding, where `<style>` is still MathML.
    @Test func textInForeignContentIsLeftAlone() {
        for markup in [
            "<math><style><!--</style><img width=1 height=1>-->",
            "<svg><![CDATA[<img width=1 height=1>]]></svg>",
            "<math><annotation-xml><style><!--</style><img width=1 height=1>-->",
            "<svg><font><style><!--</style><img width=1 height=1>-->",
            "<table><svg><style><!--</style><img width=1 height=1>-->",
        ] {
            #expect(RemoteImages.filter(markup, trackers: trackers) == markup, "\(markup)")
        }
    }

    /// `</` and anything but a letter or `>` is a bogus comment to the next `>`, so the `<style>` in it is no
    /// element, and a tag the mail's end cuts off is no tag.
    @Test func bogusCommentsAndCutOffTagsAreReadAsHTMLReadsThem() {
        #expect(filtersEverything("</ <style><PIXEL></style>"))
        #expect(filtersEverything("</1><title></title><PIXEL>"))
        let cutOff = #"<p>Hi</p><img src="https://www.example.com/p.gif" width="1" height="1""#
        #expect(RemoteImages.filter(cutOff, trackers: trackers) == cutOff)
    }

    /// A tag's self-closing `/` stays, and a `/` that ends an unquoted value stays part of it, so HTML reads the
    /// rewritten tag as it read the old one.
    @Test func aRewrittenTagKeepsItsEnd() {
        #expect(RemoteImages.filter(#"<svg><image href="https://www.example.com/p.gif" width=1 height=1/></svg>"#,
                                    trackers: trackers)
            == #"<svg><image data-pillar-href="https://www.example.com/p.gif" width=1 height=1/ alt=""></svg>"#)
    }

    /// A crafted mail can't freeze the app on open: about 128 KB of each kind of markup that makes a naive parser
    /// walk back over the whole stack or the whole text, again and again, is scanned in linear time.
    @Test func craftedMarkupTakesLinearTime() {
        let count = 16_000
        let crafted = [
            "<svg>" + String(repeating: "<g>", count: count) + String(repeating: "</x>", count: count),
            String(repeating: "<span>", count: count) + String(repeating: "</x>", count: count),
            String(repeating: "<em>", count: count) + String(repeating: "</section>", count: count),
            String(repeating: "<b><div>", count: count / 2) + String(repeating: "</b>", count: count),
            String(repeating: "<li><p>", count: count / 2) + String(repeating: "<dd>", count: count),
            "<script><!--" + String(repeating: "<script>", count: count),
            "<title>" + String(repeating: "</titl", count: count),
            "<svg>" + String(repeating: "<![CDATA[", count: count),
            String(repeating: "<!--", count: count),
            String(repeating: "<a title=\"", count: count),
            String(repeating: "<meta a ", count: count) + "viewport",
        ]
        for markup in crafted {
            let time = ContinuousClock().measure {
                _ = RemoteImages.filter(MailHTML.withoutViewport(markup), trackers: trackers)
            }
            #expect(time < .seconds(1), "\(markup.prefix(20)): \(time)")
        }
    }

    @Test func aCombiningMarkIsKeptWhereItWas() {
        let html = "<p title=\"a\"\u{301}>e\u{301}<img src=\"https://www.example.com/p.gif\" width=\"1\" height=\"1\">\u{301}x"
        #expect(RemoteImages.filter(html, trackers: trackers)
            == "<p title=\"a\"\u{301}>e\u{301}<img data-pillar-src=\"https://www.example.com/p.gif\" width=\"1\" "
            + "height=\"1\" alt=\"\">\u{301}x")
    }

    @Test func aNoBreakSpaceIsPartOfAnUnquotedValue() throws {
        #expect(try isPixel("<img title=a\u{a0}width=600 width=1 height=1 src=https://www.example.com/p.gif>"))
    }

    @Test func aLinkAfterAnAbruptCommentStillNeverLoads() {
        let html = #"<!--><link rel="preload" as="image" href="https://www.example.com/p.png"><!-- -->"#
        #expect(RemoteImages.filter(html, trackers: trackers).contains("data-pillar-href="))
    }

    /// An `<svg>` `<image>`, an `<image>` outside SVG (which HTML's parser makes an `<img>`) and an
    /// `<input type="image">` are read as `<img>` is; real ones are left alone.
    @Test func otherImageElementsAreReadToo() {
        let svg = #"<svg><image href="https://www.example.com/p.gif" width="1" height="1"/></svg>"#
        #expect(RemoteImages.filter(svg, trackers: trackers)
            == #"<svg><image data-pillar-href="https://www.example.com/p.gif" width="1" height="1" alt=""/></svg>"#)
        let xlink = #"<svg><image xlink:href="https://www.example.com/p.gif" style="display:none"/></svg>"#
        #expect(RemoteImages.filter(xlink, trackers: trackers).contains("data-pillar-xlink:href="))
        let image = #"<image src="https://www.example.com/p.gif" width=1 height=1>"#
        #expect(RemoteImages.filter(image, trackers: trackers).contains("data-pillar-src="))
        let input = #"<input type="IMAGE" src="https://www.example.com/p.gif" width="1" height="1" alt="Go">"#
        #expect(RemoteImages.filter(input, trackers: trackers)
            == #"<input type="IMAGE" data-pillar-src="https://www.example.com/p.gif" width="1" height="1" "#
            + #"data-pillar-alt="Go" alt="">"#)
        let real = #"<svg><image href="https://www.example.com/a.png" width="40" height="40"/></svg>"#
            + #"<input type="image" src="https://www.example.com/go.png" width="80" height="30">"#
            + #"<input type="text" width="1" height="1">"#
        #expect(RemoteImages.filter(real, trackers: trackers) == real)
    }

    @Test func entitiesInAttributesAreDecoded() {
        #expect(Entities.decode("a&amp;b&#46;c&#x2F;d&quot;&unknown;") == "a&b.c/d\"&unknown;")
        #expect(Entities.decode("1&#49") == "11")
    }

    // MARK: The list

    @Test func theListSkipsCommentsAndAnythingButPlainHosts() {
        let list = TrackerHosts(text: """
            # A comment
            Track.Example.com   # Its service
            track.example.com
            *.wild.example
            ^evil\\.example
            bad host.example
            -lead.example

            ok-host.example.net
            """)
        #expect(list.hosts == ["track.example.com", "ok-host.example.net"])
    }

    /// The list the app ships: at least 15 tracking hosts, each a plain host name, none twice, and none a domain
    /// whose subdomains serve senders' ordinary images.
    @Test func theShippedListHasAtLeastFifteenHosts() throws {
        let text = try String(contentsOf: #require(Bundle.main.url(forResource: "TrackerHosts", withExtension: "txt")),
                              encoding: .utf8)
        let lines = text.split(whereSeparator: \.isNewline).map { $0.prefix { $0 != "#" }.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let list = try TrackerHosts.bundled()
        #expect(list.hosts.count >= 15, "\(list.hosts.count) hosts")
        #expect(list.hosts == lines, "A line in the file isn't a plain host, or is there twice")
        #expect(list.hosts.allSatisfy { $0.contains(".") }, "A one-label host would block a whole top-level domain")
        for broad in ["appspot.com", "amazonaws.com", "cloudfront.net", "googleusercontent.com", "sendgrid.net",
                      "customeriomail.com", "mailchimp.com", "mcusercontent.com", "hubspot.com", "example.com"] {
            #expect(!list.hosts.contains(broad), "\(broad) serves ordinary images too")
        }
    }
}
