import Foundation
import GRDB
import PillarStore
import PillarSync
import Testing
import WebKit
@testable import MailWeb

/// Mails synced from the fake Gmail, in the web view. `OddMailTests`, in the app's tests, has what the thread makes of them.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct OddMailPageTests {
    private struct Token: AccessTokenProvider {
        func accessToken() async throws -> String { "fixture-token" }
    }

    private func synced(_ mode: FakeGmailServer.Mode) async throws -> (store: MailStore, client: GmailClient) {
        let client = GmailClient(tokens: Token(), baseURL: FakeGmailServer.baseURL, session: FakeGmailServer.start(mode))
        let store = try MailStore.inMemory()
        try await SyncEngine(client: client, store: store).sync()
        return (store, client)
    }

    /// The thread's one message.
    private func item(_ threadID: String, in store: MailStore) async throws -> ThreadMessage {
        var threads = MailStore.threadMessages(id: threadID).values(in: store.reader).makeAsyncIterator()
        let messages = try #require(try await threads.next())
        try #require(messages.count == 1, "\(threadID): \(messages.count) messages")
        return messages[0]
    }

    /// FR-27 with the fake Gmail offline: the newsletter's inline logo isn't on disk and can't be fetched, so it
    /// stays empty while the rest of the mail renders. The next time the message opens with a connection, the
    /// cache fetches it and it shows.
    @Test func anInlineImageShowsTheNextTimeItsMessageOpensOnline() async throws {
        defer { FakeGmailServer.serve(.offline) }
        let (store, client) = try await synced(.fixture)
        let folder = FileManager.default.temporaryDirectory.appending(path: "InlineImage-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = try AttachmentCaches.live(store: store, client: client, folder: folder)
        let item = try await item("t-news", in: store)
        guard case .html(let html) = MessageContent(item).body else {
            Issue.record("The newsletter has no HTML body")
            return
        }
        let host = try ImageHost()
        defer { host.close() }
        func open() async throws -> MailWebPage {
            let page = MailWebPage(
                open: { _ in }, images: MailImages(messageID: item.id, parts: item.bodyParts, cache: cache))
            host.show(page.webView)
            try await page.load(html)
            return page
        }

        FakeGmailServer.serve(.offline)
        let offline = try await open()
        #expect(try await offline.run("document.getElementById('scripted').textContent") == "Scripts in mail never run.")
        #expect(try await offline.logoSize() == "0x0")

        FakeGmailServer.serve(.fixture)
        let online = try await open()
        #expect(try await online.logoSize() == "160x48")
    }

    /// FR-27: each odd mail rendered in the real web view, as the thread shows it, has content taller than a line,
    /// and no mail is wider than the view: nothing is past its right edge and the page never scrolls sideways.
    /// A mail with no HTML body shows its text or its attachment list instead, as checked above.
    @Test(arguments: OddMail.fixtures)
    func everyOddMailRendersInTheWebView(fixture: OddMail.Fixture) async throws {
        defer { FakeGmailServer.serve(.offline) }
        let item = try await item(fixture.threadID, in: try await synced(.oddMail).store)
        guard case .html(let html) = MessageContent(item).body else {
            let content = MessageContent(item)
            if case .plain(let text) = content.body { #expect(!text.isEmpty) } else { #expect(!content.attachments.isEmpty) }
            return
        }
        let images = Dictionary(uniqueKeysWithValues: item.bodyParts.filter { $0.mimeType.hasPrefix("image/") }
            .map { ($0.partID, logoPNG) })
        let cache = FakeAttachmentCache(bytes: [item.id: images])
        let host = try ImageHost()
        defer { host.close() }
        let page = MailWebPage(open: { _ in }, images: MailImages(messageID: item.id, parts: item.bodyParts, cache: cache))
        var heights: [CGFloat] = []
        page.onHeight = { height in
            heights.append(height)
            page.webView.frame.size.height = height
        }
        host.show(page.webView)
        try await page.load(html)
        #expect(await waitUntil { (heights.last ?? 0) > 20 }, "\(fixture): heights \(heights)")
        // What the page's last measurement settles at: the signal decision 0176 put in place of a fixed 0.3 s.
        #expect(await waitUntil { !page.isMeasuring }, "\(fixture): the page never settled")
        let height = heights.last ?? 0
        #expect(height > 20 && height < MailHeight.height(measured: .greatestFiniteMagnitude), "\(fixture): height \(height)")

        let view = page.webView.bounds.width
        let fits = "String(document.documentElement.scrollWidth <= window.innerWidth)"
        #expect(try await page.run(fits) == "true", "\(fixture) is wider than its viewport")
        #if os(iOS)
        // The scroll view takes a new zoom's size a frame or more after WebKit's page has it: wait until it is the
        // page's own width at the page's zoom, or the view's where that is narrower, then check it.
        let pageWidth = Double(try await page.run("String(document.documentElement.scrollWidth)")) ?? 0
        let laidOut = max(view, CGFloat(pageWidth) * page.webView.pageZoom)
        #expect(await waitUntil { abs(page.webView.scrollView.contentSize.width - laidOut) < 2 },
                "\(fixture): content \(page.webView.scrollView.contentSize.width), page \(laidOut)")
        #expect(page.webView.scrollView.contentSize.width <= view + 1,
                "\(fixture): content \(page.webView.scrollView.contentSize.width) in a view \(view) wide")
        #endif
        switch fixture.number {
        case 16:
            // The table's last column is on screen, at a zoom that fits 900 pixels into the view.
            let right = try await page.run("String(document.getElementById('last-column').getBoundingClientRect().right)")
            let inner = try await page.run("String(window.innerWidth)")
            #expect(Double(right).map { $0 <= (Double(inner) ?? 0) + 1 } == true, "Last column at \(right) of \(inner)")
            // The zoom fits the table's 900 pixels to the view, and no further: not the 0.25 floor.
            let fitted = view / 900
            #expect(abs(page.webView.pageZoom - fitted) < 0.02, "Zoom \(page.webView.pageZoom), want \(fitted)")
        case 13:
            // The whole long mail is measured: its last item's bottom is inside the view's height.
            let bottom = try await page.run("String(document.getElementById('last-item').getBoundingClientRect().bottom)")
            #expect(Double(bottom).map { $0 * page.webView.pageZoom <= height + 1 } == true, "Last item at \(bottom), height \(height)")
        case 3, 15:
            // The inline image showed: the mail's only content in 15.
            let size = try await page.run("Array.from(document.images).map(i => i.naturalWidth).join(',')")
            #expect(size == "160", "\(fixture): images \(size)")
        default:
            #expect(page.webView.pageZoom == 1, "\(fixture) was zoomed to \(page.webView.pageZoom)")
        }
    }
}
