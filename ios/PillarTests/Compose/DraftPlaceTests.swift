import Foundation
import PillarSync
import Testing

struct DraftPlaceTests {
    /// Where every installed build keeps its draft. A build that looked elsewhere would lose the one it holds.
    @Test func theAppsDraftIsInApplicationSupport() throws {
        let expected = URL.applicationSupportDirectory.appending(path: "Pillar/Draft.json")
        #expect(try DraftStore.defaultURL().path == expected.path)
        #expect(expected.path.hasSuffix("/Library/Application Support/Pillar/Draft.json"))
    }
}
