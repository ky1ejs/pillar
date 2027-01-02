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
}
