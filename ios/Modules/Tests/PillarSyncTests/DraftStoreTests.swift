import Foundation
import Testing
@testable import PillarSync

/// The kept draft (`DraftStore`) with no compose sheet: what it keeps, and the files of older builds it must still
/// read. `ComposeModelTests` and `ComposeAttachmentTests`, in the app's tests, cover it through compose. Made-up
/// people on example.com.
struct DraftStoreTests {
    @Test func theDraftStoreKeepsOneDraftUntilDeleted() {
        let drafts = DraftStore.temporary()
        #expect(drafts.load() == nil)
        let first = Draft(id: UUID(), to: "ada@example.com")
        let second = Draft(id: UUID(), subject: "Garden club minutes", unconfirmed: true)
        drafts.save(first)
        #expect(drafts.load() == first)
        drafts.save(second)
        #expect(drafts.load() == second)
        drafts.delete()
        #expect(drafts.load() == nil)
        drafts.delete()
        drafts.save(Draft(id: UUID(), from: "sam@example.com"))
        #expect(drafts.load() == nil, "A draft with only a From was kept")
    }

    /// A file that isn't a draft reads as none, rather than failing compose.
    @Test func anUnreadableDraftReadsAsNone() throws {
        let drafts = DraftStore.temporary()
        try Data("not json".utf8).write(to: drafts.url)
        #expect(drafts.load() == nil)
    }

    /// A draft file written before replies existed has no kind or threading, and still reads, as a new mail.
    @Test func aDraftFromBeforeRepliesStillReads() throws {
        let drafts = DraftStore.temporary()
        let id = UUID()
        try Data("""
            {"id":"\(id.uuidString)","to":"ada@example.com","cc":"","bcc":"","subject":"Hi","body":"","unconfirmed":false}
            """.utf8).write(to: drafts.url)
        let draft = try #require(drafts.load())
        #expect(draft == Draft(id: id, to: "ada@example.com", subject: "Hi"))
        #expect(draft.kind == nil && draft.threading == nil)
    }

    /// A draft file written before attachments existed still reads, with none.
    @Test func aDraftFromBeforeAttachmentsStillReads() throws {
        let drafts = DraftStore.temporary()
        let id = UUID()
        let json = """
            {"id":"\(id.uuidString)","to":"ada@example.com","cc":"","bcc":"","subject":"Hi","body":"","unconfirmed":false}
            """
        try Data(json.utf8).write(to: drafts.url)
        let draft = try #require(drafts.load())
        #expect(draft.id == id)
        #expect(draft.to == "ada@example.com")
        #expect(draft.attachments.isEmpty)
        #expect(draft.kind == nil)
    }
}
