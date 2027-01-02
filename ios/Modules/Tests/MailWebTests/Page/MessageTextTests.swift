import Foundation
import PillarSync
import Testing
@testable import MailWeb

struct MessageTextTests {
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
        // The system's detector picks a bare `www.` address's scheme, by its version: http on macOS 27.0, https on 27.2.
        #expect(links.first?.1 == "https://tasks.example.com/a/B-7")
        #expect(["http://www.example.com", "https://www.example.com"].contains(links.last?.1))
        #expect(MessageText.linked("No links here.").runs.allSatisfy { $0.link == nil })
    }
}
