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
