import Foundation
import PillarStore
import Testing
@testable import Pillar

struct MessageTextTests {
    private func part(_ type: String, _ text: String?) -> MessagePart {
        MessagePart(partID: "0", mimeType: type, text: text, size: text?.utf8.count ?? 0)
    }

    @Test func thePlainPartWinsOverHTML() {
        let parts = [part("text/plain", "Plain words."), part("text/html", "<p>HTML words.</p>")]
        #expect(MessageText.body(parts) == "Plain words.")
    }

    @Test func htmlAloneIsConvertedToText() {
        let parts = [part("text/html", "<div><p>Count me in.</p><p>I&#39;ll book a table for <b>three</b>.</p></div>")]
        #expect(MessageText.body(parts) == "Count me in.\n\nI'll book a table for three.")
    }

    @Test func attachedTextFilesAreNotTheBody() {
        let notes = MessagePart(partID: "2", mimeType: "text/plain", filename: "notes.txt", text: "Attached notes.", size: 15)
        #expect(MessageText.body([part("text/html", "<p>HTML words.</p>"), notes]) == "HTML words.")
        #expect(MessageText.body([part("text/plain", "Plain words."), notes]) == "Plain words.")
        let fetched = MessagePart(partID: "3", mimeType: "text/plain", text: "Fetched.", attachmentID: "a3", size: 8)
        #expect(MessageText.body([fetched]) == nil)
    }

    @Test func noTextPartMeansNoBody() {
        #expect(MessageText.body([]) == nil)
        #expect(MessageText.body([MessagePart(partID: "1", mimeType: "image/png", attachmentID: "a1", size: 9)]) == nil)
    }

    @Test func htmlDropsScriptsStylesAndCommentsAndKeepsLines() {
        let html = """
            <html><head><title>T</title><style>p { color: red }</style></head>
            <body><!-- hidden --><script>alert(1)</script>
            <h1>Minutes</h1>Line one<br>Line   two<br/>
            <ul><li>Bulbs</li><li>Shed &amp; key</li></ul>
            <p>&lt;tag&gt; &quot;quoted&quot; caf&#xE9;&nbsp;open</p></body></html>
            """
        #expect(MessageText.plainText(fromHTML: html) == """
            Minutes
            Line one
            Line two

            • Bulbs
            • Shed & key

            <tag> "quoted" café open
            """)
    }

    @Test func unknownEntitiesAndBareAmpersandsStay() {
        #expect(MessageText.decodeEntities("Fish & chips &bogus; &#;") == "Fish & chips &bogus; &#;")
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
