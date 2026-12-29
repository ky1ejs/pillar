import Foundation
import Testing
@testable import PillarAvatars

/// What is read of a company's home page (decision 0161). The pages are made up.
@Suite(.timeLimit(.minutes(10)))
struct HomePageReaderTests {
    /// The addresses `page` names, which must not depend on how its bytes were split.
    private static func addresses(_ page: String) -> [String] {
        let data = Data(page.utf8)
        var whole = HomePageReader(), byByte = HomePageReader()
        whole.read(data)
        for byte in data { byByte.read(Data([byte])) }
        #expect(whole.icons == byByte.icons && whole.isDone == byByte.isDone, "\(page)")
        return whole.icons.map(\.address)
    }

    private static let link = "<link rel=icon href=/a.png>"

    /// The two shops' form, with its attributes on lines of their own.
    @Test func aShopsIconIsFound() {
        let page = """
            <!doctype html>
            <html class="no-js" lang="en">
              <head>
                <meta charset="utf-8">
                <script>window.a = "<link rel='icon' href='/no.png'>";</script>
                <link rel="stylesheet" href="//shop.example/cdn/shop/t/1/base.css">
                <link
                  rel="icon"
                  type="image/png"
                  href="//shop.example/cdn/shop/files/mark.png?crop=center&height=32&v=17&width=32"
                >
              </head>
            """
        #expect(Self.addresses(page) == ["//shop.example/cdn/shop/files/mark.png?crop=center&height=32&v=17&width=32"])
    }

    @Test(arguments: [
        // Which links count.
        ("<link rel=icon href=/a.png>", ["/a.png"]), ("<LINK REL='Shortcut ICON' HREF='/A.png'/>", ["/A.png"]),
        ("<link rel=apple-touch-icon href=/a.png>", ["/a.png"]), ("<link rel='\n icon\t' href=/a.png>", ["/a.png"]),
        ("<link rel=mask-icon href=/a.svg>", []), ("<link rel=apple-touch-icon-precomposed href=/a.png>", []),
        ("<link rel=icons href=/a.png>", []), ("<link rel=stylesheet href=/a.css>", []), ("<link href=/a.png>", []),
        ("<link rel=icon>", []), ("<link rel=icon href>", []), ("<link rel=icon href=''>", []), ("<link rel=icon href=' '>", []),
        ("<links rel=icon href=/a.png>", []), ("<a rel=icon href=/a.png>", []), ("</link rel=icon href=/a.png>", []),
        ("<link rel=icon type=image/svg+xml href=/a.svg>", []), ("<link rel=icon type=image/jpeg href=/a>", ["/a"]),
        // How attributes are written.
        ("<link href=/a.png rel=icon>", ["/a.png"]), ("<link href = \"/a.png\" x rel = 'icon'>", ["/a.png"]),
        ("<link rel=\"icon\"href=\"/a.png\">", ["/a.png"]), ("<link\rrel=icon\u{0C}href=/a.png\n>", ["/a.png"]),
        ("<link/rel=icon/href=/a.png>", []), ("<link/rel=icon /href=/a.png>", ["/a.png"]),
        ("<link rel=icon href=/a.png/>", ["/a.png/"]), ("<link rel=icon href=/a.png href=/b.png>", ["/a.png"]),
        ("<link rel=icon rel=stylesheet href=/a.png>", ["/a.png"]), ("<link title='>' rel=icon href='/a>b.png'>", ["/a>b.png"]),
        ("<link rel=icon data-href=/a.png>", []), ("<link rel=icon href='/a.png", []), ("<link rel=icon href=/a.png", []),
        // Addresses.
        ("<link rel=icon href=' /a\n.png\t'>", ["/a.png"]), ("<link rel=icon href='/a?b=1&amp;c=2&#38;d&#x26;e&amp'>", ["/a?b=1&c=2&d&e&amp"]),
        ("<link rel=icon href='&#x2F;&#47;b.example&#x2F;a'>", ["//b.example/a"]),
        ("<link rel=icon href='/&bogus;&#xFFFFFF;&#;&;a'>", ["/&bogus;&#xFFFFFF;&#;&;a"]),
        // What isn't an element.
        ("<!-- \(link) -->", []), ("<!-- > \(link) --><link rel=icon href=/b.png>", ["/b.png"]),
        ("<!-->\(link)", ["/a.png"]), ("<!--->\(link)", ["/a.png"]), ("<!----!>\(link)", ["/a.png"]), ("<!--!>\(link)", []),
        ("<!-- - -- > \(link)", []), ("<!- \(link)", []), ("<!- >\(link)", ["/a.png"]), ("<?php \(link)", []),
        ("<!doctype html>\(link)", ["/a.png"]), ("</ \(link)", []), ("<<link rel=icon href=/a.png>", ["/a.png"]),
        ("< \(link)", ["/a.png"]), ("a < b > c \(link)", ["/a.png"]),
        ("<script>\(link)</script>", []), ("<script>'</scripts>\(link)'</script >\(link)", ["/a.png"]),
        ("<SCRIPT src=a/>\(link)</ScRiPt>", []), ("<script>\(link)", []),
        ("<script><!-- <script>\(link)</script>\(link) --></script>\(link)", ["/a.png"]),
        ("<script><!-- </script>\(link)", ["/a.png"]), ("<script><!-- <script> --></script>\(link)", ["/a.png"]),
        ("<style>\(link)</style>", []), ("<title>\(link)</title>", []), ("<template>\(link)</template>", []),
        ("<textarea>\(link)</textarea>", []), ("<noscript>\(link)</noscript>", ["/a.png"]),
        // Where the head ends.
        ("<head>\(link)</head><link rel=icon href=/b.png>", ["/a.png"]), ("\(link)<body><link rel=icon href=/b.png>", ["/a.png"]),
        ("<header>\(link)</header>\(link)", ["/a.png", "/a.png"]), ("<!-- </head> --><script></head></script>\(link)", ["/a.png"]),
        ("", []), ("\u{0}\u{FFFD}<\u{0}link rel=icon href=/a.png>", []),
    ])
    func aPageNamesItsIcons(page: String, addresses: [String]) {
        #expect(Self.addresses(page) == addresses, "\(page)")
    }

    /// Bytes that are no text at all.
    @Test func anyBytesAreRead() {
        var random = SystemRandomNumberGenerator()
        for _ in 0..<50 {
            var reader = HomePageReader()
            reader.read(Data((0..<4_096).map { _ in UInt8.random(in: 0...255, using: &random) }))
            #expect(!reader.isDone || reader.icons.count < HomePageReader.iconLimit)
        }
    }

    /// How much of a side an avatar can use, which says what is asked for first.
    @Test(arguments: [
        ("rel=icon", 32), ("rel=apple-touch-icon", 120), ("rel=icon sizes=16x16", 16), ("rel=icon sizes='16x16 48X48'", 48),
        ("rel=icon sizes=96x64", 64), ("rel=icon sizes=512x512", 120), ("rel=icon sizes=2048x2048", 0), ("rel=icon sizes=any", 32),
        ("rel=apple-touch-icon sizes=57x57", 57), ("rel=icon sizes='x 0x0 -1x5 9x 99999999x99999999'", 32),
    ])
    func anIconsSizeIsRead(attributes: String, useful: Int) {
        var reader = HomePageReader()
        reader.read(Data("<link \(attributes) href=/a.png>".utf8))
        #expect(reader.icons == [.init(address: "/a.png", useful: useful)])
    }

    // MARK: Bounds

    @Test func readingEndsAtTheLimit() {
        let icon = Data(Self.link.utf8)
        for (space, isFound) in [(HomePageReader.byteLimit - icon.count, true), (HomePageReader.byteLimit - icon.count + 1, false)] {
            var reader = HomePageReader()
            reader.read(Data(repeating: 0x20, count: space))
            #expect(!reader.isDone)
            reader.read(icon + Data("   ".utf8))
            #expect(reader.isDone && reader.icons.count == (isFound ? 1 : 0))
        }
    }

    @Test func whatIsKeptIsBounded() {
        var reader = HomePageReader()
        reader.read(Data(String(repeating: Self.link, count: 1_000).utf8))
        #expect(reader.icons.count == HomePageReader.iconLimit)
        for (length, isKept) in [(2_048, true), (2_049, false)] {
            #expect(Self.addresses("<link rel=icon href='\(String(repeating: "a", count: length))'>").isEmpty != isKept)
        }
        let picture = "data:image/png;base64," + String(repeating: "A", count: 50_000)
        #expect(Self.addresses("<link rel=icon href='\(picture)'>\(Self.link)") == ["/a.png"])
    }

    /// Pages of the most bytes read, each made of what costs a step the most, by what it repeats. The time of a page four
    /// times as long is about four times as much; one that went over the page again for each part would take minutes.
    @Test func theCostliestPagesAreReadInTime() {
        func long(_ attributes: String, _ text: String) -> String {
            "<link \(attributes)'\(String(repeating: text, count: 2_040 / text.utf8.count))'>"
        }
        let pages: [(name: String, start: String, part: String)] = [
            ("text", "", "a"), ("less than", "", "<"), ("tags", "", "<a>"), ("icons", "", "<link rel=icon href=/a>"),
            ("links", "", "<link href=/a>"), ("references", "", long("rel=icon href=", "&amp;")),
            ("ampersands", "", long("rel=icon href=", "&")), ("combining marks", "", long("rel=icon href=", "\u{345}\u{35D}")),
            ("rel words", "", long("href=/a rel=", "a ")), ("sizes", "", long("rel=icon href=/a sizes=", "1x1 ")),
            ("one value", "<link rel=icon href='", "a"), ("one name", "<link ", "a"), ("names", "<link ", " a"),
            ("one attribute again", "<link ", " rel=''"), ("comments", "", "<!---->"), ("a comment", "<!--a", "--!"),
            ("scripts", "", "<script></script>"), ("a script", "<script>", "</script"),
            ("scripts in a script", "<script>", "<!--<script </script -->"), ("titles", "", "<title>a</title>"),
        ]
        var times: [(String, Duration)] = []
        for page in pages {
            var text = Data(page.start.utf8)
            let part = Data(page.part.utf8)
            while text.count < HomePageReader.byteLimit { text += part }
            let start = Duration.onThisThread
            var reader = HomePageReader()
            reader.read(text)
            times.append((page.name, .onThisThread - start))
            #expect(reader.isDone, "\(page.name)")
            // About 0.006 seconds in the app's optimised build. This one took up to 0.24 at background priority on a busy Mac.
            #expect(times.last!.1 < .seconds(5), "\(page.name)")
        }
        let costs = times.sorted { $0.1 > $1.1 }.map { "\($0): \($1)" }.joined(separator: "\n")
        Attachment.record(Data(costs.utf8), named: "home-page-costs.txt")
    }
}
