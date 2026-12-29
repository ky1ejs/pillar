import ComposeFeature
import Foundation
import PillarStore
import PillarSync
import Testing
@testable import Pillar

/// The previews of compose's attachments (`ComposeAttachmentPreview`), alone and in the sheet. Made-up files.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct ComposeAttachmentPreviewTests {
    /// The thumbnail is made off the main thread, from the file, as a square of the side asked: a wide image's
    /// middle, so the filled preview is no wider than its square, nor its frame for VoiceOver (PILLAR-333). One no
    /// larger than asked is its shorter side square. A file that isn't an image gives none.
    @Test func aThumbnailIsMadeOffTheMainThreadAsASquareOfItsSide() async throws {
        let png = try pickedFile("Hall plan.png", FakeGmailServer.logo)
        let image = try #require(await ComposeAttachmentThumbnail.thumbnail(of: png, side: 40))
        #expect(image.width == 40 && image.height == 40, "The 160 by 48 logo's thumbnail is \(image.width) by \(image.height)")
        let small = try #require(await ComposeAttachmentThumbnail.thumbnail(of: png, side: 120))
        #expect(small.width == 48 && small.height == 48, "Got \(small.width) by \(small.height)")
        let text = try pickedFile("notes.txt", Data("Not an image.\n".utf8))
        #expect(await ComposeAttachmentThumbnail.thumbnail(of: text, side: 40) == nil)
    }

    /// Each preview's state renders: an image with its thumbnail, a file with its type's icon, one downloading, one
    /// that needs a connection, one that failed, and a photo still loading.
    @Test func eachPreviewStateRenders() async throws {
        let png = try pickedFile("Hall plan.png", FakeGmailServer.logo)
        let image = try #require(await ComposeAttachmentThumbnail.thumbnail(of: png, side: 40))
        try render(ComposeAttachmentThumbnail(file: png, systemImage: "photo", thumbnail: image))
        let states: [(String, String, ComposeModel.AttachmentState?, URL?)] = [
            ("Hall plan.png", "image/png", nil, png),
            ("Café notes.txt", "text/plain", nil, nil),
            ("receipt.txt", "text/plain", .fetching, nil),
            ("voucher.png", "image/png", .needsConnection, nil),
            ("A very long name for a made-up file of the spring fair.pdf", "application/pdf", .failed, nil),
        ]
        for (index, (name, type, state, file)) in states.enumerated() {
            try render(ComposeAttachmentPreview(
                filename: name, mimeType: type, detail: "12 KB", state: state, thumbnailFile: file,
                accessibilityLabel: name, index: index, canRemove: true) {})
        }
        try render(ComposeLoadingPhotoPreview(index: 0))
    }

    /// A sheet with a photo and a file under its message renders.
    @Test func aSheetWithPreviewsRenders() throws {
        let model = ComposeOpener.newMail(on: try ComposeFixture.store())
        model.attachTestFile()
        model.attachTestFile()
        try render(ComposeView(model: model) {})
    }
}
