import Foundation
import Testing
@testable import PillarSync

/// FR-25: the hosts whose images never load.
struct TrackerHostsTests {
    private let trackers = TrackerHosts(["tracker.example", "t.example.com"])

    @Test func theListSkipsCommentsAndAnythingButPlainHosts() {
        let list = TrackerHosts(text: """
            # A comment
            Track.Example.com   # Its service
            track.example.com
            *.wild.example
            ^evil\\.example
            bad host.example
            -lead.example

            ok-host.example.net
            """)
        #expect(list.hosts == ["track.example.com", "ok-host.example.net"])
    }

    @Test func aHostMatchesItselfAndItsSubdomainsOnly() {
        #expect(trackers.contains(host: "tracker.example"))
        #expect(trackers.contains(host: "a.b.TRACKER.example."))
        #expect(!trackers.contains(host: "nottracker.example"))
        #expect(!trackers.contains(host: "tracker.example.evil.example"))
    }

    /// The list the app ships: at least 15 tracking hosts, each a plain host name, none twice, and none a domain
    /// whose subdomains serve senders' ordinary images. All 19 count, those sourced for clicks only too (PILLAR-D56,
    /// A; decision 0069).
    @Test func theShippedListHasAtLeastFifteenHosts() throws {
        let text = try String(contentsOf: #require(TrackerHosts.file), encoding: .utf8)
        let lines = text.split(whereSeparator: \.isNewline).map { $0.prefix { $0 != "#" }.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let list = try TrackerHosts.bundled()
        #expect(list.hosts.count >= 15, "\(list.hosts.count) hosts")
        #expect(list.hosts == lines, "A line in the file isn't a plain host, or is there twice")
        #expect(list.hosts.allSatisfy { $0.contains(".") }, "A one-label host would block a whole top-level domain")
        for broad in ["appspot.com", "amazonaws.com", "cloudfront.net", "googleusercontent.com", "sendgrid.net",
                      "customeriomail.com", "mailchimp.com", "mcusercontent.com", "hubspot.com", "example.com"] {
            #expect(!list.hosts.contains(broad), "\(broad) serves ordinary images too")
        }
    }
}
