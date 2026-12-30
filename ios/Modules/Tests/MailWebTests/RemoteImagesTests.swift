import Foundation
import PillarSync
import Testing
@testable import Pillar

/// FR-25: which of a mail's remote image references load, judged from the facts the check reads from WebKit's DOM
/// (`RemoteImages.decide`). `MailWebViewTests` runs the check itself in a real web view. `PillarSyncTests` has the tests
/// of the app's fetch and of the tracker host list.
struct RemoteImagesTests {
    private let trackers = TrackerHosts(["tracker.example", "t.example.com"])
    private let real = URL(string: "https://www.example.com/i.png")!

    private func image(_ url: URL? = nil, hidden: Bool = false, width: Double?, height: Double?,
                       srcset: [URL?] = [], sources: [Int] = []) -> RemoteImages.Reference {
        RemoteImages.Reference(kind: .image(hidden: hidden, width: width, height: height, sources: sources),
                               urls: [url ?? real] + srcset)
    }

    private func isPixel(_ reference: RemoteImages.Reference) -> Bool {
        RemoteImages.decide([reference], trackers: trackers)[0].isPixel
    }

    // MARK: Declared tiny

    /// Width and height both 0 or 1, or one of them 0 or 1 and the other not declared.
    @Test(arguments: [(1.0, 1.0), (0, 0), (1, nil), (nil, 0), (0.5, 1), (1, 0)] as [(Double?, Double?)])
    func declaredTinyIsAPixel(width: Double?, height: Double?) {
        #expect(isPixel(image(width: width, height: height)), "\(String(describing: width)) by \(String(describing: height))")
    }

    @Test(arguments: [(2.0, 2.0), (600, 1), (1, 600), (nil, nil), (390, 10), (16, 16), (10, nil)] as [(Double?, Double?)])
    func anythingElseIsNot(width: Double?, height: Double?) {
        #expect(!isPixel(image(width: width, height: height)), "\(String(describing: width)) by \(String(describing: height))")
    }

    /// A pixel loads nothing: none of its URLs is allowed, and nor are its picture's sources.
    @Test func aPixelAndItsSourcesLoadNothing() {
        let source = RemoteImages.Reference(kind: .source(width: nil, height: nil),
                                            urls: [URL(string: "https://www.example.com/a.gif")])
        let decisions = RemoteImages.decide([source, image(width: 1, height: 1, sources: [0])], trackers: trackers)
        #expect(decisions == [RemoteImages.Decision(isPixel: false, allowed: [nil]),
                              RemoteImages.Decision(isPixel: true, allowed: [nil])])
    }

    @Test func aRealImageAndItsSourcesLoad() {
        let a = URL(string: "https://www.example.com/a.png")!, b = URL(string: "https://www.example.com/b.png")!
        let source = RemoteImages.Reference(kind: .source(width: nil, height: nil), urls: [a])
        let decisions = RemoteImages.decide([source, image(width: 160, height: 48, srcset: [b], sources: [0])],
                                            trackers: trackers)
        #expect(decisions == [RemoteImages.Decision(isPixel: false, allowed: [a]),
                              RemoteImages.Decision(isPixel: false, allowed: [real, b])])
    }

    /// FR-25: a `<picture>` whose source declares 1 by 1 is a pixel, whatever its `<img>` declares, since WebKit
    /// lays the `<img>` out at the source's size; a source that just misses leaves it to the `<img>`.
    @Test func aTinySourceMakesItsPictureAPixel() {
        let a = URL(string: "https://www.example.com/a.gif")!
        let tiny = RemoteImages.Reference(kind: .source(width: 1, height: 1), urls: [a])
        let decisions = RemoteImages.decide([tiny, image(width: 600, height: 400, sources: [0])], trackers: trackers)
        #expect(decisions == [RemoteImages.Decision(isPixel: false, allowed: [nil]),
                              RemoteImages.Decision(isPixel: true, allowed: [nil])])
        let wide = RemoteImages.Reference(kind: .source(width: 600, height: 1), urls: [a])
        #expect(!RemoteImages.decide([wide, image(width: 600, height: 400, sources: [0])], trackers: trackers)[1].isPixel)
    }

    // MARK: Hidden

    @Test func hiddenIsAPixel() {
        #expect(isPixel(image(hidden: true, width: 300, height: 100)))
        #expect(!isPixel(image(hidden: false, width: 300, height: 100)))
    }

    // MARK: Tracker hosts and schemes

    @Test(arguments: [
        "https://tracker.example/o.gif", "https://open.tracker.example/o.gif", "http://TRACKER.EXAMPLE/o.gif",
        "https://a.b.t.example.com/o", "https://user@tracker.example:8443/o", "https://tracker.example./o",
    ])
    func aListedHostOrItsSubdomainIsAPixel(url: String) {
        #expect(isPixel(image(URL(string: url), width: 600, height: 200)), "\(url)")
        #expect(isPixel(image(width: 600, height: 200, srcset: [URL(string: url)])), "\(url) in srcset")
    }

    @Test(arguments: [
        "https://nottracker.example/o.gif", "https://tracker.example.evil.example/o",
        "https://example.com/t.example.com", "https://www.example.com/?u=tracker.example", "https://ttracker.example/o",
    ])
    func anyOtherHostIsNot(url: String) {
        #expect(!isPixel(image(URL(string: url), width: 600, height: 200)), "\(url)")
    }

    /// Only https at an unlisted host loads; http, `cid:`, the app's own scheme and anything WebKit couldn't
    /// resolve stay blocked. A CSS or `background` URL at a tracker host stays blocked, and its reference isn't a pixel.
    @Test func onlyHTTPSAtAnUnlistedHostIsAllowed() {
        let urls = ["https://www.example.com/a.png", "http://www.example.com/a.png", "cid:logo@example.com",
                    "pillar-image:0123", "https://tracker.example/b.png", "data:image/gif;base64,R0lGOD"]
            .map { URL(string: $0) } + [nil]
        let decision = RemoteImages.decide([RemoteImages.Reference(kind: .url, urls: urls)], trackers: trackers)[0]
        #expect(!decision.isPixel)
        #expect(decision.allowed == [urls[0]] + Array(repeating: nil, count: 6))
    }

    /// The check's message, as WebKit hands it over, read into references: JavaScript's `null` is `NSNull`.
    @Test func theChecksMessageIsRead() {
        let body: [Any] = [
            ["kind": "image", "urls": ["https://www.example.com/i.png", NSNull()], "hidden": false,
             "width": NSNumber(value: 1), "height": NSNull(), "sources": [NSNumber(value: 2)]],
            ["kind": "url", "urls": ["https://www.example.com/b.png"]],
            ["kind": "source", "urls": [], "width": NSNumber(value: 1), "height": NSNull()],
            "not a reference",
        ]
        #expect(RemoteImages.references(from: body) == [
            RemoteImages.Reference(kind: .image(hidden: false, width: 1, height: nil, sources: [2]), urls: [real, nil]),
            RemoteImages.Reference(kind: .url, urls: [URL(string: "https://www.example.com/b.png")]),
            RemoteImages.Reference(kind: .source(width: 1, height: nil), urls: []),
            RemoteImages.Reference(kind: .url, urls: []),
        ])
        #expect(RemoteImages.references(from: ["done": true]).isEmpty)
    }
}

extension TrackerHosts {
    /// A list of these hosts, read as the file is.
    init(_ hosts: [String]) { self.init(text: hosts.joined(separator: "\n")) }
}
