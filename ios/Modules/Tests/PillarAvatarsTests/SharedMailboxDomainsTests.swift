import Foundation
import PillarSync
import Testing
@testable import PillarAvatars

/// The bundled list of domains where anyone can have an address (decision 0099).
struct SharedMailboxDomainsTests {
    @Test func aListedDomainMatchesInAnyCaseWithATrailingDotAndBySubdomain() {
        let list = SharedMailboxDomains(text: """
            # A comment
            mailbox.example.com   # Anyone can have an address
            """)
        for domain in ["mailbox.example.com", "MailBox.Example.COM", "mailbox.example.com.", "ada.mailbox.example.com"] {
            #expect(list.contains(domain), "\(domain)")
        }
        for domain in ["example.com", "notmailbox.example.com", "mailbox.example.com.example.net", ""] {
            #expect(!list.contains(domain), "\(domain)")
        }
    }

    @Test func theShippedListHoldsTheWellKnownServicesAndNoLineIsSkipped() throws {
        let list = try #require(SharedMailboxDomains.bundled)
        for domain in ["gmail.com", "googlemail.com", "outlook.com", "hotmail.com", "live.com", "yahoo.com", "icloud.com",
                       "me.com", "aol.com", "proton.me", "gmx.net", "fastmail.com", "GMAIL.com.",
                       "outlook.cz", "live.de", "hotmail.nl", "yahoo.com.mx", "myyahoo.com", "ada.outlook.com.gr"] {
            #expect(list.contains(domain), "\(domain)")
        }
        #expect(!list.contains("example.com") && !list.contains("com"))

        let lines = try Self.lines
        #expect(!lines.isEmpty && lines.allSatisfy(TrackerHosts.isPlainHost), "A line isn't a plain domain")
        #expect(Set(lines).count == lines.count, "A line is there twice")
        #expect(lines.allSatisfy { $0.contains(".") }, "A one-label line would cover a whole top-level domain")
    }

    /// The shipped file's domains, a line each.
    static var lines: [String] {
        get throws {
            try String(contentsOf: #require(SharedMailboxDomains.file), encoding: .utf8).split(whereSeparator: \.isNewline)
                .map { $0.prefix { $0 != "#" }.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        }
    }
}
