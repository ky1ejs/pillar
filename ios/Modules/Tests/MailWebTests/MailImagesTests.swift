import Foundation
import PillarStore
import PillarSync
import Testing
@testable import MailWeb

/// Which parts of a message a `cid:` URL gets, and with what bytes. `InlineImagePageTests` shows them in a page.
struct MailImagesTests {
    /// The web view serves only the parts the HTML shows inline: a `cid:` URL for the PDF attachment, which the
    /// markup doesn't link, gets nothing.
    @Test func onlyPartsShownInlineAreServed() async throws {
        let cache = FakeAttachmentCache(bytes: [InlineFixture.messageID: ["2": logoPNG, "3": Data("%PDF-1.4".utf8)]])
        let images = MailImages(messageID: InlineFixture.messageID, parts: InlineFixture.parts, cache: cache)
        #expect(images.parts.map(\.partID) == ["2"])
        let logo = try await images.image(for: try #require(URL(string: "cid:\(InlineFixture.contentID)")))
        #expect(logo.data == logoPNG && logo.mimeType == "image/png")
        await #expect(throws: MailImages.Failure.noSuchPart) {
            try await images.image(for: try #require(URL(string: "cid:agenda@mail.example.com")))
        }
    }

    /// FR-27: a part whose type isn't an image's is served only if its bytes are one; any others keep their attachment row.
    @Test(arguments: ["src", "srcset"])
    func aGenericPartWithOtherBytesIsNoImage(attribute: String) async throws {
        let html = "<p id='t'>Hello</p><img id='logo' \(attribute)='cid:\(InlineFixture.contentID)'>"
        var parts = InlineFixture.parts
        parts[0].text = html
        parts[1].mimeType = "application/octet-stream"
        let invalidBytes = Data("<html>Not an image</html>".utf8)
        parts[1].inlineData = invalidBytes
        let cache = FakeAttachmentCache(bytes: [InlineFixture.messageID: ["2": invalidBytes]])
        let images = MailImages(messageID: InlineFixture.messageID, parts: parts, cache: cache)
        let url = try #require(URL(string: "cid:\(InlineFixture.contentID)"))
        await #expect(throws: MailImages.Failure.invalidImage) { try await images.image(for: url) }
        #expect(AttachmentRow.rows(messageID: InlineFixture.messageID, parts: parts).map(\.filename)
            == ["logo.png", "agenda.pdf"])
    }
}
