import Foundation
import PillarStore
import Testing
@testable import Pillar

struct MessageTextTests {
    private func part(_ type: String, _ text: String?) -> MessagePart {
        MessagePart(partID: "0", mimeType: type, text: text, size: text?.utf8.count ?? 0)
    }

    @Test func theHTMLPartWinsOverPlain() {
        let parts = [part("text/plain", "Plain words."), part("text/html", "<p>HTML words.</p>")]
        #expect(MessageText.body(parts) == .html("<p>HTML words.</p>"))
    }

    @Test func plainAloneIsText() {
        #expect(MessageText.body([part("text/plain", "One."), part("text/plain", "Two.")]) == .plain("One.\n\nTwo."))
    }

    /// PILLAR-252: web addresses in plain text are links, and nothing else is: the app opens no other link from a mail.
    @Test func webAddressesInPlainTextAreLinks() {
        let text = "😀 See https://tasks.example.com/a/B-7, or www.example.com.\nWrite to ada@example.com, 020 7946 0000, "
            + "ftp://files.example.com/x or mailto:ada@example.com."
        let linked = MessageText.linked(text)
        #expect(String(linked.characters) == text)
        let links = linked.runs.compactMap { run in
            run.link.map { (String(linked[run.range].characters), $0.absoluteString) }
        }
        #expect(links.map(\.0) == ["https://tasks.example.com/a/B-7", "www.example.com"])
        #expect(links.map(\.1) == ["https://tasks.example.com/a/B-7", "http://www.example.com"])
        #expect(MessageText.linked("No links here.").runs.allSatisfy { $0.link == nil })
    }

    @Test func attachedTextFilesAreNotTheBody() {
        let notes = MessagePart(partID: "2", mimeType: "text/plain", filename: "notes.txt", text: "Attached notes.", size: 15)
        #expect(MessageText.body([part("text/html", "<p>HTML words.</p>"), notes]) == .html("<p>HTML words.</p>"))
        #expect(MessageText.body([part("text/plain", "Plain words."), notes]) == .plain("Plain words."))
        let page = MessagePart(partID: "4", mimeType: "text/html", filename: "page.html", text: "<p>Page</p>", size: 11)
        #expect(MessageText.body([part("text/plain", "Plain words."), page]) == .plain("Plain words."))
        let fetched = MessagePart(partID: "3", mimeType: "text/plain", text: "Fetched.", attachmentID: "a3", size: 8)
        #expect(MessageText.body([fetched]) == nil)
    }

    @Test func noTextPartMeansNoBody() {
        #expect(MessageText.body([]) == nil)
        #expect(MessageText.body([MessagePart(partID: "1", mimeType: "image/png", attachmentID: "a1", size: 9)]) == nil)
    }

    /// FR-27 (odd mail 9): an HTML part with nothing to show gives way to a plain part that has words, and plain
    /// parts of white space are skipped (odd mail 8), so neither leaves the body blank.
    @Test func anEmptyPartNeverWinsOverAFullOne() {
        let words = part("text/plain", "The plain part has the words.")
        for empty in ["<html><body>\r\n</body></html>\r\n", "", "  \n", "<div><br></div>", "<style>p{}</style>"] {
            #expect(MessageText.body([words, part("text/html", empty)]) == .plain("The plain part has the words."),
                    "\(empty.debugDescription)")
        }
        let html = part("text/html", "<p>The HTML part has the words.</p>")
        #expect(MessageText.body([part("text/plain", ""), html]) == .html("<p>The HTML part has the words.</p>"))
        #expect(MessageText.body([part("text/plain", " \r\n"), part("text/plain", "Two.")]) == .plain("Two."))
    }

    /// HTML with only an image, or a `cid:` image in CSS, shows something and stays the body; HTML with nothing at
    /// all is still the body when there is nothing better.
    @Test func htmlWithOnlyAnImageIsStillTheBody() {
        let plain = part("text/plain", "Words.")
        for markup in [#"<img src="cid:photo@example.com" alt="">"#, #"<div style="background:url(cid:a@example.com)"></div>"#,
                       "<svg width='9' height='9'></svg>"] {
            #expect(MessageText.body([plain, part("text/html", markup)]) == .html(markup), "\(markup)")
        }
        #expect(MessageText.body([part("text/html", "<html><body></body></html>")]) == .html("<html><body></body></html>"))
        #expect(MessageText.body([part("text/plain", "  ")]) == nil)
    }

    /// FR-27: what the thread shows for a message is never nothing: a body, the attachment list (odd mail 10), or the
    /// placeholder.
    @Test func aMessageAlwaysHasSomethingToShow() {
        func item(_ parts: [MessagePart], snippet: String = "") -> ThreadMessage {
            ThreadMessage(
                message: Message(id: "m1", threadID: "t1", internalDate: .now, labelIDs: [], snippet: snippet,
                                 headers: MessageHeaders(subject: "", from: EmailAddress(address: "ada@example.com"))),
                bodyParts: parts)
        }
        let pdf = MessagePart(partID: "", mimeType: "application/pdf", filename: "statement.pdf", attachmentID: "a1",
                              size: 4096)
        let attachmentOnly = MessageContent(item([pdf]))
        #expect(attachmentOnly.body == nil)
        #expect(attachmentOnly.attachments.map(\.filename) == ["statement.pdf"])
        #expect(attachmentOnly.placeholder == nil)

        #expect(MessageContent(item([], snippet: "Fish &amp; chips")).placeholder == "Fish & chips")
        #expect(MessageContent(item([], snippet: " ")).placeholder == "This message has no text.")
        let plain = MessageContent(item([part("text/plain", "Hi.")]))
        #expect(plain.body == .plain("Hi.") && plain.attachments.isEmpty && plain.placeholder == nil)
    }

    @Test func listDatesShowTheTimeTodayTheDayThisYearAndTheDateBefore() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let now = Date(timeIntervalSince1970: 1_797_000_000) // 2026-12-12
        let today = MessageText.listDate(now.addingTimeInterval(-3600), now: now, calendar: calendar)
        let thisYear = MessageText.listDate(now.addingTimeInterval(-86_400 * 30), now: now, calendar: calendar)
        let lastYear = MessageText.listDate(now.addingTimeInterval(-86_400 * 400), now: now, calendar: calendar)
        #expect(Set([today, thisYear, lastYear]).count == 3)
        #expect(today.contains(":"))
        #expect(lastYear.contains("2025"))
    }
}
