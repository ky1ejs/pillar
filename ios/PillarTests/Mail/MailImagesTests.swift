import Foundation
import PillarStore
import PillarSync
import Testing
import UIKit
import WebKit
@testable import Pillar

/// A made-up 160 by 48 PNG, the fake Gmail's newsletter logo.
let logoPNG = FakeGmailServer.logo

/// FR-27: a message with an HTML body that shows part 2, a PNG, by `cid:`, and has a PDF attachment.
enum InlineFixture {
    static let messageID = "m-inline"
    static let contentID = "logo.1@mail.example.com"
    static let html = "<p id='t'>Hello</p><img id='logo' src='cid:\(contentID)' alt=''><p>After the logo.</p>"

    static let parts = [
        MessagePart(partID: "1", mimeType: "text/html", text: html, size: html.utf8.count),
        MessagePart(partID: "2", mimeType: "image/png", filename: "logo.png", attachmentID: "att-2",
                    size: logoPNG.count, contentID: contentID, isInline: true),
        MessagePart(partID: "3", mimeType: "application/pdf", filename: "agenda.pdf", attachmentID: "att-3", size: 9),
    ]
}

/// An attachment cache that counts the fetches it makes. A part it holds "on disk" is served with no fetch; any
/// other part is fetched from `remote`, the way Gmail would serve it, as the network allows: at once, failing as
/// with no connection, or once the test releases it.
actor CountingCache: AttachmentCaching {
    enum Network { case online, offline, held }

    private let folder = FileManager.default.temporaryDirectory
        .appending(path: "CountingCache-\(UUID().uuidString)", directoryHint: .isDirectory)
    private var onDisk: [String: Data]
    private let remote: [String: Data]
    private var network: Network
    private var held: [CheckedContinuation<Void, Never>] = []
    /// Fetches made, one for each request of a part that wasn't on disk.
    private(set) var fetches = 0

    /// `onDisk` and `remote`: bytes by part id, all of message `InlineFixture.messageID`.
    init(onDisk: [String: Data] = [:], remote: [String: Data] = [:], network: Network = .online) {
        self.onDisk = onDisk
        self.remote = remote
        self.network = network
    }

    var heldFetches: Int { held.count }

    func file(messageID: String, partID: String) async throws -> URL {
        guard messageID == InlineFixture.messageID else { throw GmailError.notFound }
        if let data = onDisk[partID] { return try write(data, partID) }
        fetches += 1
        switch network {
        case .online: break
        case .offline: throw URLError(.notConnectedToInternet)
        case .held: await withCheckedContinuation { held.append($0) }
        }
        guard let data = remote[partID] else { throw GmailError.notFound }
        onDisk[partID] = data
        return try write(data, partID)
    }

    /// Lets every held fetch go on, and later ones at once.
    func release() {
        network = .online
        for continuation in held { continuation.resume() }
        held = []
    }

    private func write(_ data: Data, _ partID: String) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: partID)
        try data.write(to: url, options: .atomic)
        return url
    }

    func removeFilesOfDeletedMessages() async throws {}
    func removeAllFiles() async throws {}
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct MailImagesTests {
    private func page(_ cache: any AttachmentCaching, parts: [MessagePart] = InlineFixture.parts) -> MailWebPage {
        MailWebPage(open: { _ in }, images: MailImages(messageID: InlineFixture.messageID, parts: parts, cache: cache))
    }

    /// FR-27: an `<img src="cid:...">` whose Content-ID matches a part of the message shows that part: the image's
    /// natural size is the PNG's own, 160 by 48, which an image that failed to load (0 by 0) never has.
    @Test func anInlineImageShows() async throws {
        let host = try ImageHost()
        defer { host.close() }
        let page = page(FakeAttachmentCache(bytes: [InlineFixture.messageID: ["2": logoPNG]]))
        host.show(page.webView)
        try await page.load(InlineFixture.html)
        #expect(try await page.logoSize() == "160x48")
        #expect(try await page.text() == "Hello")
    }

    @Test(arguments: [
        ("<img id='logo'src='CID_URL'>", true, false),
        ("<img id='logo'srcset='CID_URL 1x'>", true, true),
        ("<picture><source srcset='CID_URL 1x'><img id='logo'></picture>", true, true),
        ("<video><source srcset='CID_URL 1x'></video><img id='logo'>", false, true),
        ("<picture><source media='not all' srcset='CID_URL 1x'><img id='logo'></picture>", false, true),
        ("<picture><source type='text/plain' srcset='CID_URL 1x'><img id='logo'></picture>", false, true),
        ("<textarea><img srcset='CID_URL 1x'></textarea><img id='logo'>", false, true),
        ("<picture><source type='image/png' srcset='CID_URL 1x'><img id='logo'></picture>", true, true),
        ("<template><img srcset='CID_URL 1x'></template><img id='logo'>", false, true),
        ("<picture><source srcset='cid:first@example.com 1x'><source srcset='CID_URL 1x'><img id='logo'></picture>", false, true),
        ("<img id='logo' srcset='cid:first@example.com 1x, CID_URL 1x'>", false, true),
    ])
    func webKitLoadsSelectedCIDImagesAndKeepsResponsiveAttachments(markup: String, shows: Bool, keepsRow: Bool) async throws {
        let url = "cid:\(InlineFixture.contentID)"
        let html = markup.replacingOccurrences(of: "CID_URL", with: url)
        var parts = InlineFixture.parts
        parts[0].text = html
        let host = try ImageHost()
        defer { host.close() }
        let cache = CountingCache(remote: ["2": logoPNG])
        let page = page(cache, parts: parts)
        host.show(page.webView)
        try await page.load(html)

        let current = markup.contains("cid:first@example.com") ? "cid:first@example.com" : ""
        #expect(try await page.run("document.getElementById('logo').currentSrc") == (shows ? url : current))
        #expect(try await page.logoSize() == (shows ? "160x48" : "0x0"))
        #expect(await cache.fetches == (shows ? 1 : 0))
        #expect(AttachmentRow.rows(messageID: InlineFixture.messageID, parts: parts).map(\.partID)
            == (keepsRow ? ["2", "3"] : ["3"]))
    }

    @Test(arguments: ["src", "srcset"])
    func aGenericPartShowsOnlyIfItsBytesMatchTheImageType(attribute: String) async throws {
        let html = "<p id='t'>Hello</p><img id='logo' \(attribute)='cid:\(InlineFixture.contentID)'>"
        var parts = InlineFixture.parts
        parts[0].text = html
        parts[1].mimeType = "application/octet-stream"
        #expect(AttachmentRow.rows(messageID: InlineFixture.messageID, parts: parts).map(\.partID) == ["2", "3"])

        parts[1].inlineData = logoPNG
        let host = try ImageHost()
        defer { host.close() }
        let page = page(CountingCache(onDisk: ["2": logoPNG]), parts: parts)
        host.show(page.webView)
        try await page.load(html)
        #expect(try await page.logoSize() == "160x48")
        #expect(AttachmentRow.rows(messageID: InlineFixture.messageID, parts: parts).map(\.partID) == (attribute == "src" ? ["3"] : ["2", "3"]))

        let invalidBytes = Data("<html>Not an image</html>".utf8)
        parts[1].inlineData = invalidBytes
        let cache = CountingCache(onDisk: ["2": invalidBytes])
        let images = MailImages(messageID: InlineFixture.messageID, parts: parts, cache: cache)
        let url = try #require(URL(string: "cid:\(InlineFixture.contentID)"))
        await #expect(throws: MailImages.Failure.invalidImage) { try await images.image(for: url) }
        #expect(AttachmentRow.rows(messageID: InlineFixture.messageID, parts: parts).map(\.filename)
            == ["logo.png", "agenda.pdf"])
    }

    /// FR-27: an inline image already on disk shows with no fetch.
    @Test(arguments: [false, true])
    func anImageOnDiskShowsWithNoFetch(hasGenericAlternative: Bool) async throws {
        var parts = InlineFixture.parts
        var onDisk = ["2": logoPNG]
        if hasGenericAlternative {
            let invalidBytes = Data("Not a PNG".utf8)
            parts.insert(MessagePart(
                partID: "1.1", mimeType: "application/octet-stream", filename: "alt.png",
                size: invalidBytes.count, contentID: InlineFixture.contentID, inlineData: invalidBytes), at: 1)
            onDisk["1.1"] = invalidBytes
        }
        let cache = CountingCache(onDisk: onDisk)
        let host = try ImageHost()
        defer { host.close() }
        let page = page(cache, parts: parts)
        host.show(page.webView)
        try await page.load(InlineFixture.html)
        #expect(try await page.logoSize() == "160x48")
        #expect(await cache.fetches == 0)
    }

    /// FR-27: an inline image that isn't on disk is fetched through the cache once, when its message opens, and
    /// shows. The next time the message opens it is on disk, and nothing is fetched again.
    @Test func anImageNotOnDiskIsFetchedOnceWhenItsMessageOpens() async throws {
        let cache = CountingCache(remote: ["2": logoPNG])
        let host = try ImageHost()
        defer { host.close() }
        let first = page(cache)
        host.show(first.webView)
        try await first.load(InlineFixture.html)
        #expect(try await first.logoSize() == "160x48")
        #expect(await cache.fetches == 1)

        let again = page(cache)
        host.show(again.webView)
        try await again.load(InlineFixture.html)
        #expect(try await again.logoSize() == "160x48")
        #expect(await cache.fetches == 1)
    }

    /// FR-27: while an image's fetch is under way the rest of the mail is shown and measured, and the image shows
    /// once its bytes arrive, in the same document: nothing loads the mail again.
    @Test func anImageShowsWhenItArrivesWithoutAReload() async throws {
        let cache = CountingCache(remote: ["2": logoPNG], network: .held)
        let host = try ImageHost()
        defer { host.close() }
        let page = page(cache)
        let heights = HeightLog()
        page.onHeight = { heights.all.append($0) }
        host.show(page.webView)
        let loading = Task { try await page.load(InlineFixture.html) }

        #expect(await waitUntil { await cache.heldFetches == 1 }, "The fetch never started")
        #expect(await page.showsText("Hello"), "The text didn't show while the image was on its way")
        #expect(await waitUntil { (heights.all.last ?? 0) > 20 }, "Not measured before the image: \(heights.all)")
        #expect(try await page.logoSize() == "0x0")
        // A mark on this document: a reload would make a new one without it.
        try await page.run("document.documentElement.dataset.pillarTest = 'same'; ''")

        await cache.release()
        try await loading.value
        #expect(await waitUntil { (try? await page.logoSize()) == "160x48" }, "The image never showed")
        #expect(try await page.run("String(document.documentElement.dataset.pillarTest)") == "same")
        #expect(await cache.fetches == 1)
    }

    /// FR-27: a `cid:` link that names no part, and one whose fetch fails, each leave the rest of the mail rendered
    /// and the other image shown.
    @Test func aMissingOrFailedImageLeavesTheRestOfTheMail() async throws {
        let html = """
            <p id='t'>Hello</p><img id='logo' src='cid:\(InlineFixture.contentID)'>
            <img id='none' src='cid:nobody@mail.example.com'><img id='gone' src='cid:gone@mail.example.com'>
            <p>The end.</p>
            """
        let gone = MessagePart(partID: "4", mimeType: "image/png", attachmentID: "att-4", size: 10,
                               contentID: "gone@mail.example.com", isInline: true)
        let parts = [MessagePart(partID: "1", mimeType: "text/html", text: html, size: html.utf8.count)]
            + InlineFixture.parts.dropFirst() + [gone]
        // Part 4 is neither on disk nor on the "server", so its fetch fails as Gmail's 404 does.
        let cache = CountingCache(onDisk: ["2": logoPNG])
        let host = try ImageHost()
        defer { host.close() }
        let page = page(cache, parts: parts)
        host.show(page.webView)
        try await page.load(html)
        #expect(try await page.text() == "Hello")
        #expect(try await page.logoSize() == "160x48")
        #expect(try await page.size(of: "none") == "0x0")
        #expect(try await page.size(of: "gone") == "0x0")
        #expect(await cache.fetches == 1)
    }

    /// With no images to serve (no cache given), a `cid:` image stays empty and the mail still renders.
    @Test func aPageWithNoImagesStillRenders() async throws {
        let host = try ImageHost()
        defer { host.close() }
        let page = MailWebPage(open: { _ in })
        host.show(page.webView)
        try await page.load(InlineFixture.html)
        #expect(try await page.text() == "Hello")
        #expect(try await page.logoSize() == "0x0")
    }

    /// The web view serves only the parts the HTML shows inline: a `cid:` URL for the PDF attachment, which the
    /// markup doesn't link, gets nothing.
    @Test func onlyPartsShownInlineAreServed() async throws {
        let cache = CountingCache(onDisk: ["2": logoPNG, "3": Data("%PDF-1.4".utf8)])
        let images = MailImages(messageID: InlineFixture.messageID, parts: InlineFixture.parts, cache: cache)
        #expect(images.parts.map(\.partID) == ["2"])
        let logo = try await images.image(for: try #require(URL(string: "cid:\(InlineFixture.contentID)")))
        #expect(logo.data == logoPNG && logo.mimeType == "image/png")
        await #expect(throws: MailImages.Failure.noSuchPart) {
            try await images.image(for: try #require(URL(string: "cid:agenda@mail.example.com")))
        }
    }
}

@MainActor
private final class HeightLog {
    var all: [CGFloat] = []
}

/// A window of its own in the test host's scene, as wide as a phone, for web views to load in.
@MainActor
final class ImageHost {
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

extension MailWebPage {
    /// Runs the app's own JavaScript in its own world and returns the result as text.
    @discardableResult
    func run(_ script: String) async throws -> String {
        let value = try await webView.evaluateJavaScript(script, in: nil, contentWorld: .defaultClient)
        return value as? String ?? String(describing: value)
    }

    /// The natural size of image `id`, as `<width>x<height>`: `0x0` for an image that hasn't loaded.
    func size(of id: String) async throws -> String {
        try await run("""
            (() => { const i = document.getElementById('\(id)'); return i ? i.naturalWidth + 'x' + i.naturalHeight : 'none'; })()
            """)
    }

    func logoSize() async throws -> String { try await size(of: "logo") }

    /// The text of the fixture's `t` paragraph.
    func text() async throws -> String {
        try await run("String(document.getElementById('t') && document.getElementById('t').textContent)")
    }

    /// Whether the fixture's `t` paragraph reads `text` within about 10 seconds.
    func showsText(_ expected: String) async -> Bool {
        await waitUntil { (try? await self.text()) == expected }
    }
}

/// Whether `condition` holds within about 10 seconds, checked every tenth of a second.
@MainActor
func waitUntil(_ condition: () async -> Bool) async -> Bool {
    for _ in 0..<100 {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(100))
    }
    return await condition()
}
