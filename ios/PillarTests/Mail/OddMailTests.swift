import Foundation
import MailFeature
import MailWeb
import PillarStore
import PillarSync
import Testing
import UIKit
import WebKit
@testable import Pillar

/// FR-27: every mail in the odd-mail set (`OddMail`, PILLAR-126) decodes to something the thread shows, and every
/// HTML one renders in the real web view with content and fits the screen's width. Each mail goes through the
/// whole path: the fake Gmail's `odd-mail` mode serves its `messages.get` JSON, a real sync stores it, and the
/// thread's model reads it back. In `MailModelTests`, which runs alone, since these switch the fake's one mode for
/// the whole process.
extension MailModelTests {
    /// A store synced from the odd-mail set.
    private func oddMailStore() async throws -> MailStore {
        defer { FakeGmailServer.serve(.offline) }
        let client = GmailClient(
            tokens: FixedToken(), baseURL: FakeGmailServer.baseURL, session: FakeGmailServer.start(.oddMail))
        let store = try MailStore.inMemory()
        try await SyncEngine(client: client, store: store).sync()
        return store
    }

    /// The fixture's one message, as the thread's model has it.
    private func item(_ fixture: OddMail.Fixture, in store: MailStore) throws -> ThreadMessage {
        let thread = openThread(fixture.threadID, in: store)
        try #require(thread.messages.count == 1, "\(fixture): \(thread.messages.count) messages")
        return thread.messages[0]
    }

    /// FR-27: the set has a mail of each odd kind, and every one of them gives the thread a web view body, a text
    /// body or an attachment list to show, never nothing.
    @Test func everyOddMailHasSomethingToShow() async throws {
        #expect(OddMail.fixtures.count >= 12)
        let store = try await oddMailStore()
        #expect(try store.inboxThreadIDs() == Set(OddMail.fixtures.map(\.threadID)))
        var shown: [Int: MessageContent] = [:]
        for fixture in OddMail.fixtures {
            let item = try item(fixture, in: store)
            let content = MessageContent(item)
            #expect(content.body != nil || !content.attachments.isEmpty, "\(fixture) has nothing to show")
            if case .html(let html) = content.body {
                // HTML with nothing to show gives way to a plain part that has words.
                let words = MessagePart(partID: "words", mimeType: "text/plain", text: "Words.", size: 6)
                let besideWords = ThreadMessage(message: item.message, bodyParts: item.bodyParts + [words])
                #expect(MessageContent(besideWords).body == .html(html), "\(fixture)'s HTML is blank")
            }
            shown[fixture.number] = content
        }

        func html(_ number: Int) -> String {
            if case .html(let html)? = shown[number]?.body { return html }
            return ""
        }
        // The charsets: each reads as its sender wrote it.
        #expect(html(4).contains("Café crème at the Mühle, ‘six o’clock’ – see you there."))
        #expect(html(5).contains("会議は金曜日の午後三時です。"))
        #expect(html(6).contains("Résumé attached — naïve façade, ✓ checked."))
        #expect(html(7).contains("来週の月曜日は休みです。"))
        // An empty part never wins over a full one.
        #expect(html(8).contains("this HTML part has the words"))
        #expect(shown[9]?.body == .plain("The HTML part of this mail is empty; this plain part has the words."))
        // Attachments are the body when there is no text, and are listed beside it otherwise.
        #expect(shown[10]?.attachments.map(\.filename) == ["statement.pdf"])
        #expect(shown[3]?.attachments.map(\.filename) == ["invoice.pdf"], "Only the PDF is listed, not the inline badge")
        #expect(html(11).contains("Garden club planning"))
        #expect(shown[11]?.attachments.map(\.mimeType).contains("application/ics") == true)
        // The forwarded mail's own text shows beside the note it came with.
        #expect(html(12).contains("Forwarding this so you know.") && html(12).contains("The plumber comes on"))
        #expect(html(13).utf8.count > 900_000)
        #expect(html(15).contains("cid:photo.odd-15@example.com") && shown[15]?.attachments.isEmpty == true)
    }

    /// FR-27: each odd mail rendered in the real web view, as the thread shows it, has content taller than a line,
    /// and no mail is wider than the view: nothing is past its right edge and the page never scrolls sideways.
    /// A mail with no HTML body shows its text or its attachment list instead, as checked above.
    @Test(arguments: OddMail.fixtures)
    func everyOddMailRendersInTheWebView(fixture: OddMail.Fixture) async throws {
        let store = try await oddMailStore()
        let item = try item(fixture, in: store)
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
        #expect(await within { (heights.last ?? 0) > 20 }, "\(fixture): heights \(heights)")
        // What the page's last measurement settles at: the signal decision 0176 put in place of a fixed 0.3 s.
        #expect(await within { !page.isMeasuring }, "\(fixture): the page never settled")
        let height = heights.last ?? 0
        #expect(height > 20 && height < MailHeight.height(measured: .greatestFiniteMagnitude), "\(fixture): height \(height)")

        let view = page.webView.bounds.width
        let fits = "String(document.documentElement.scrollWidth <= window.innerWidth)"
        #expect(try await page.run(fits) == "true", "\(fixture) is wider than its viewport")
        // The scroll view takes a new zoom's size a frame or more after WebKit's page has it: wait until it is the
        // page's own width at the page's zoom, or the view's where that is narrower, then check it.
        let pageWidth = Double(try await page.run("String(document.documentElement.scrollWidth)")) ?? 0
        let laidOut = max(view, CGFloat(pageWidth) * page.webView.pageZoom)
        #expect(await within { abs(page.webView.scrollView.contentSize.width - laidOut) < 2 },
                "\(fixture): content \(page.webView.scrollView.contentSize.width), page \(laidOut)")
        #expect(page.webView.scrollView.contentSize.width <= view + 1,
                "\(fixture): content \(page.webView.scrollView.contentSize.width) in a view \(view) wide")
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

/// Whether `condition` holds within 30 seconds, checked every hundredth of a second, so it returns as soon as it does.
@MainActor
private func within(_ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(30)
    while ContinuousClock.now < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}
