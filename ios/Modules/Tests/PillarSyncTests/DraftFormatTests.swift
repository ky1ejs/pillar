import Foundation
import Testing
@testable import PillarSync

/// The draft on disk is mail its writer hasn't sent, and an update of the app must open it. The files below are what
/// `DraftStore` wrote at commit 66b7043, while it was in the app target, byte for byte (run on a Mac). Never edit one
/// to make a test pass: an installed build may hold a file like it.
struct DraftFormatTests {
    /// A reply to all with every field set and a file attached in compose.
    private static let reply = #"""
        {"to":"Ada Fernsby <ada@example.com>, bruno","subject":"Re: Spring fair","unconfirmed":true,"attachments":[{"mimeType":"text\/plain","id":"A2D4C6E8-1357-4B9D-8ACE-0F1E2D3C4B5A","source":{"file":{}},"filename":"Stall list.txt","size":33}],"id":"6F1B2A9C-0D3E-4C57-8A41-2B7E90C5D101","cc":"cleo@example.com","kind":"replyAll","from":"sam.alias@example.com","body":"Hi Ada,\n\nSee \"plan\/v2\" 😀 café.\n","bcc":"dev@example.com","threading":{"inReplyTo":"<fair-2@mail.example.com>","threadID":"t-fair","references":["<fair-1@mail.example.com>","<fair-2@mail.example.com>"]}}
        """#
    /// A reply to the sender alone.
    private static let plainReply = #"""
        {"id":"D85A1C3E-7F42-4B60-A9D1-6E2C0B4F8A04","bcc":"","subject":"Re: Bike shed key","kind":"reply","cc":"","unconfirmed":false,"attachments":[],"threading":{"threadID":"t-shed","inReplyTo":"<shed-1@mail.example.com>","references":["<shed-1@mail.example.com>"]},"to":"Bruno Vale <bruno@example.com>","body":"It's under the blue pot."}
        """#
    /// A forward, whose attachment is still a part of the original.
    private static let forward = #"""
        {"to":"","subject":"Fwd: Your receipt","unconfirmed":false,"attachments":[{"size":2048,"id":"B7C9E1F3-2468-4DAC-9BDF-1A2B3C4D5E6F","mimeType":"application\/pdf","filename":"receipt.pdf","source":{"original":{"messageID":"m-receipt-1","partID":"0.1"}}}],"id":"94E3B7D0-5A26-4F18-B3C9-7D8E6F5A4B02","cc":"","kind":"forward","body":"","bcc":""}
        """#
    /// A new mail with only a recipient.
    private static let new = #"""
        {"to":"ada@example.com","subject":"","unconfirmed":false,"attachments":[],"id":"3C0E7D52-6B1F-4A8E-9D27-5F4B8A1C2E03","cc":"","body":"","bcc":""}
        """#

    /// An empty folder with a draft file named as the app names it.
    private func draftFile(_ json: String? = nil) throws -> DraftStore {
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "DraftFormat-\(UUID())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: "Draft.json", directoryHint: .notDirectory)
        if let json { try Data(json.utf8).write(to: url) }
        return DraftStore(url: url)
    }

    @Test func aReplyKeptByAnEarlierBuildOpensWithItsFile() throws {
        let drafts = try draftFile(Self.reply)
        let folder = drafts.url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: folder) }
        // Where that build put the attached file's bytes.
        let bytes = Data("Stall list: bakes, bikes, books.\n".utf8)
        let kept = folder.appending(path: "Draft-attachments/6F1B2A9C-0D3E-4C57-8A41-2B7E90C5D101")
        try FileManager.default.createDirectory(at: kept, withIntermediateDirectories: true)
        try bytes.write(to: kept.appending(path: "A2D4C6E8-1357-4B9D-8ACE-0F1E2D3C4B5A"))

        let draft = try #require(drafts.load())
        #expect(draft.id.uuidString == "6F1B2A9C-0D3E-4C57-8A41-2B7E90C5D101")
        #expect(draft.from == "sam.alias@example.com")
        #expect(draft.to == "Ada Fernsby <ada@example.com>, bruno")
        #expect(draft.cc == "cleo@example.com" && draft.bcc == "dev@example.com")
        #expect(draft.subject == "Re: Spring fair" && draft.body == "Hi Ada,\n\nSee \"plan/v2\" 😀 café.\n")
        #expect(draft.unconfirmed)
        #expect(draft.kind == .replyAll)
        #expect(draft.threading?.threadID == "t-fair")
        #expect(draft.threading?.inReplyTo == "<fair-2@mail.example.com>")
        #expect(draft.threading?.references == ["<fair-1@mail.example.com>", "<fair-2@mail.example.com>"])
        let file = try #require(draft.attachments.first)
        #expect(draft.attachments.count == 1)
        #expect(file.filename == "Stall list.txt" && file.mimeType == "text/plain" && file.size == 33)
        #expect(file.source == .file)
        #expect(try drafts.fileData(of: file.id, draft: draft.id) == bytes)
    }

    @Test func aForwardKeptByAnEarlierBuildOpensWithItsOriginalsAttachment() throws {
        let drafts = try draftFile(Self.forward)
        defer { try? FileManager.default.removeItem(at: drafts.url.deletingLastPathComponent()) }
        let draft = try #require(drafts.load())
        #expect(draft.kind == .forward && draft.subject == "Fwd: Your receipt")
        #expect(draft.from == nil && draft.threading == nil && !draft.unconfirmed)
        #expect(draft.attachments.map(\.id.uuidString) == ["B7C9E1F3-2468-4DAC-9BDF-1A2B3C4D5E6F"])
        #expect(draft.attachments.map(\.source) == [.original(messageID: "m-receipt-1", partID: "0.1")])
    }

    /// What this build writes has the same fields, names and values, so a build before it would open it too.
    @Test(arguments: [reply, plainReply, forward, new])
    func aDraftIsWrittenAsAnEarlierBuildWroteIt(json: String) throws {
        let old = try draftFile(json)
        let new = try draftFile()
        defer {
            for drafts in [old, new] {
                try? FileManager.default.removeItem(at: drafts.url.deletingLastPathComponent())
            }
        }
        new.save(try #require(old.load()))
        let written = try JSONSerialization.jsonObject(with: Data(contentsOf: new.url)) as? NSDictionary
        #expect(try written == JSONSerialization.jsonObject(with: Data(json.utf8)) as? NSDictionary)
        #expect(written != nil)
    }

    /// The names an attached file's bytes are kept under.
    @Test func anAttachedFileIsKeptWhereAnEarlierBuildKeptIt() throws {
        let drafts = try draftFile()
        let folder = drafts.url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: folder) }
        let draftID = try #require(UUID(uuidString: "6F1B2A9C-0D3E-4C57-8A41-2B7E90C5D101"))
        let fileID = try #require(UUID(uuidString: "A2D4C6E8-1357-4B9D-8ACE-0F1E2D3C4B5A"))
        try drafts.keepFile(Data("Notes".utf8), as: fileID, draft: draftID)
        #expect(try FileManager.default.subpathsOfDirectory(atPath: folder.path).sorted() == [
            "Draft-attachments",
            "Draft-attachments/6F1B2A9C-0D3E-4C57-8A41-2B7E90C5D101",
            "Draft-attachments/6F1B2A9C-0D3E-4C57-8A41-2B7E90C5D101/A2D4C6E8-1357-4B9D-8ACE-0F1E2D3C4B5A",
        ])
    }
}
