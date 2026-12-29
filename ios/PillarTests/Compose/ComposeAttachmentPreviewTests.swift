import ComposeFeature
import Foundation
import Testing
@testable import Pillar

/// The previews of compose's attachments (`ComposeAttachmentPreview`) in the sheet. Made-up files. The previews alone,
/// and the thumbnail, are tested in `ComposeFeatureTests`.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct ComposeAttachmentPreviewTests {
    /// A sheet with a photo and a file under its message renders.
    @Test func aSheetWithPreviewsRenders() throws {
        let model = ComposeOpener.newMail(on: try ComposeFixture.store())
        model.attachTestFile()
        model.attachTestFile()
        try render(ComposeView(model: model) {})
    }
}
