import Foundation
import PillarStore
import PillarSync
import Testing
@testable import MailWeb

/// Which parts of a message a `cid:` URL gets, and with what bytes. ios/PillarTests/Mail/MailImagesTests.swift shows them in
/// a page.
struct MailImagesTests {
    private static let messageID = "m-inline"
    private static let contentID = "logo.1@mail.example.com"
    private static let html = "<p id='t'>Hello</p><img id='logo' src='cid:\(contentID)' alt=''><p>After the logo.</p>"
    /// The fake Gmail's newsletter logo, a PNG.
    private static let logo = FakeGmailServer.logo

    /// A message whose HTML shows part 2 by `cid:`, and has a PDF attachment, as the app's `InlineFixture`.
    private static let parts = [
        MessagePart(partID: "1", mimeType: "text/html", text: html, size: html.utf8.count),
        MessagePart(partID: "2", mimeType: "image/png", filename: "logo.png", attachmentID: "att-2",
                    size: logo.count, contentID: contentID, isInline: true),
        MessagePart(partID: "3", mimeType: "application/pdf", filename: "agenda.pdf", attachmentID: "att-3", size: 9),
    ]

    /// The web view serves only the parts the HTML shows inline: a `cid:` URL for the PDF attachment, which the
    /// markup doesn't link, gets nothing.
    @Test func onlyPartsShownInlineAreServed() async throws {
        let cache = FakeAttachmentCache(bytes: [Self.messageID: ["2": Self.logo, "3": Data("%PDF-1.4".utf8)]])
        let images = MailImages(messageID: Self.messageID, parts: Self.parts, cache: cache)
        #expect(images.parts.map(\.partID) == ["2"])
        let logo = try await images.image(for: try #require(URL(string: "cid:\(Self.contentID)")))
        #expect(logo.data == Self.logo && logo.mimeType == "image/png")
        await #expect(throws: MailImages.Failure.noSuchPart) {
            try await images.image(for: try #require(URL(string: "cid:agenda@mail.example.com")))
        }
    }

    /// FR-27: a part whose type isn't an image's is served only if its bytes are one; any others keep their attachment row.
    @Test(arguments: ["src", "srcset"])
    func aGenericPartWithOtherBytesIsNoImage(attribute: String) async throws {
        let html = "<p id='t'>Hello</p><img id='logo' \(attribute)='cid:\(Self.contentID)'>"
        var parts = Self.parts
        parts[0].text = html
        parts[1].mimeType = "application/octet-stream"
        let invalidBytes = Data("<html>Not an image</html>".utf8)
        parts[1].inlineData = invalidBytes
        let cache = FakeAttachmentCache(bytes: [Self.messageID: ["2": invalidBytes]])
        let images = MailImages(messageID: Self.messageID, parts: parts, cache: cache)
        let url = try #require(URL(string: "cid:\(Self.contentID)"))
        await #expect(throws: MailImages.Failure.invalidImage) { try await images.image(for: url) }
        #expect(AttachmentRow.rows(messageID: Self.messageID, parts: parts).map(\.filename)
            == ["logo.png", "agenda.pdf"])
    }
}
