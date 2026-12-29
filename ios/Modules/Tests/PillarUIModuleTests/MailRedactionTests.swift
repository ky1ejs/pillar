import SwiftUI
import Testing
@testable import PillarUI

/// The seam: `redactedMail()` asks the installed `MailRedactor` for a mark behind the view, unless mail is covered.
/// The mark here is a red square, in place of the iPhone app's Bugger mark.
@MainActor
struct MailRedactionTests {
    private static let redactor = MailRedactor { AnyView(Color.red) }

    private func pixels(_ view: some View) throws -> Data {
        let renderer = ImageRenderer(content: view.frame(width: 20, height: 20))
        renderer.scale = 1
        return try #require(renderer.cgImage?.dataProvider?.data as Data?)
    }

    /// Whether the drawing differs from that of the same clear view with no `redactedMail()`: only a mark can change it.
    private func drawsAMark(redactor: MailRedactor?, covered: Bool = false) throws -> Bool {
        let plain = try pixels(Color.clear)
        let marked = try pixels(
            Color.clear.redactedMail().environment(\.mailRedactor, redactor).environment(\.mailIsCovered, covered))
        return plain != marked
    }

    @Test func withNothingInstalledTheViewIsLeftAlone() throws {
        #expect(try !drawsAMark(redactor: nil))
    }

    @Test func anInstalledMarkIsBehindTheView() throws {
        #expect(try drawsAMark(redactor: Self.redactor))
    }

    @Test func aCoveredViewHasNoMark() throws {
        #expect(try !drawsAMark(redactor: Self.redactor, covered: true))
    }
}
