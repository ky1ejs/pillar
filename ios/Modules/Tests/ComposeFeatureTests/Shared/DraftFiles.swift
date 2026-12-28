import Foundation
import PillarSync
import Testing
@testable import Pillar

/// The kept draft as the app's tests read it from disk. `PillarSync` keeps these to itself, since the app never calls
/// them, so they are worked out from the one place it does give out: where an attached file's bytes are,
/// `<name>-attachments/<draft id>/<attachment id>` beside `<name>.json` (decision 0067).
extension DraftStore {
    /// The folder of draft `draftID`'s attachment files.
    func attachmentsFolder(draft draftID: UUID) -> URL {
        fileURL(of: UUID(), draft: draftID).deletingLastPathComponent()
    }

    /// The folder holding every draft's attachment folder.
    var attachmentsRoot: URL { attachmentsFolder(draft: UUID()).deletingLastPathComponent() }

    /// The draft's own file.
    var url: URL {
        let name = attachmentsRoot.lastPathComponent
        precondition(name.hasSuffix("-attachments"), "DraftStore names its files another way: \(name)")
        return attachmentsRoot.deletingLastPathComponent()
            .appending(path: name.dropLast("-attachments".count) + ".json", directoryHint: .notDirectory)
    }

    /// The draft in the file, whatever the store says of its send, or nil when there is none that reads.
    func load() -> Draft? {
        try? JSONDecoder().decode(Draft.self, from: Data(contentsOf: url))
    }
}

struct DraftPlaceTests {
    /// Where every installed build keeps its draft. A build that looked elsewhere would lose the one it holds.
    @Test func theAppsDraftIsInApplicationSupport() throws {
        let expected = URL.applicationSupportDirectory.appending(path: "Pillar/Draft.json")
        #expect(try DraftStore.defaultURL().path == expected.path)
        #expect(expected.path.hasSuffix("/Library/Application Support/Pillar/Draft.json"))
    }
}
