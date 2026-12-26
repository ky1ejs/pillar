import PillarStore
import SwiftUI
import Testing
import UIKit
@testable import Pillar

/// The avatar in a rendered inbox row, found by its circle's colour.
@MainActor
struct InboxRowAvatarTests {
    private static let ada = EmailAddress(name: "Ada Fernsby", address: "ada@example.com")

    /// The avatar is a 40 pt circle at the row's right edge at the default and the largest text size, while the row's
    /// text grows and its snippet still wraps to a second line.
    @Test(arguments: [DynamicTypeSize.large, .accessibility5])
    func theAvatarKeepsItsSizeWhileTheTextWraps(size: DynamicTypeSize) throws {
        let long = try rendered(snippet: String(repeating: "Are we still on for Friday? ", count: 10), size)
        let short = try rendered(snippet: "Hi", size)
        Attachment.record(try #require(long.image.pngData()), named: "inbox-row-\(size).png")

        for row in [long, short] {
            let circle = try #require(row.avatar, "No avatar in the row")
            #expect(abs(circle.width - AvatarView.size) <= 1 && abs(circle.height - AvatarView.size) <= 1, "\(circle)")
            #expect(abs(circle.maxX - row.image.size.width) <= 1, "The avatar isn't at the row's right edge: \(circle)")
            #expect(circle.minY <= 1, "The avatar isn't beside the sender's line: \(circle)")
        }
        #expect(AvatarView.size == 40)
        let line = UIFont.preferredFont(
            forTextStyle: .subheadline,
            compatibleWith: UITraitCollection(preferredContentSizeCategory: size == .large ? .large : .accessibilityExtraExtraExtraLarge)
        ).lineHeight
        #expect(long.image.size.height - short.image.size.height > line * 0.8, "The snippet didn't wrap")
    }

    /// A row is as tall as the same row without its avatar, whose snippet wraps at the same width. Below the default
    /// text size the circle shrinks to the height of the sender and subject lines to allow that.
    @Test(arguments: [DynamicTypeSize.xSmall, .small, .medium, .large, .accessibility5], [1, 2])
    func theAvatarAddsNoHeight(size: DynamicTypeSize, snippetLines: Int) throws {
        let snippet = snippetLines == 1 ? "Hi" : String(repeating: "Are we still on for Friday? ", count: 10)
        let row = try rendered(snippet: snippet, size)
        let plain = try image(of: RowWithoutAvatar(thread: thread(snippet: snippet)), size)
        #expect(row.image.size.height == plain.size.height)

        let lines = try image(of: RowWithoutAvatar.Lines(thread: thread(snippet: snippet)), size).size.height
        let circle = try #require(row.avatar, "No avatar in the row")
        let expected = size < .large ? lines : AvatarView.size
        #expect(size >= .large || lines < AvatarView.size, "The lines have room for the full circle: \(lines)")
        #expect(abs(circle.width - expected) <= 1 && abs(circle.height - expected) <= 1, "\(circle), lines \(lines)")
        #expect(circle.maxY <= lines + 0.5, "The avatar reaches the snippet: \(circle), lines \(lines)")
        Attachment.record(try #require(row.image.pngData()), named: "inbox-row-\(size)-\(snippetLines).png")
    }

    /// With long senders, a message count and a full date, the row is still no taller than without the avatar, and as
    /// tall as with a short sender: the date stays on one line in the narrower space.
    @Test(arguments: DynamicTypeSize.allCases, [300.0, 350.0])
    func aCrowdedRowGainsNoHeight(size: DynamicTypeSize, width: Double) throws {
        var crowded = thread(snippet: "Hi")
        crowded.senderNames = ["Ada Fernsby", "Bartholomew Quill"]
        crowded.messageCount = 12
        crowded.lastMessageDate = Date(timeIntervalSince1970: 1_734_000_000)
        let row = try image(of: InboxRow(thread: crowded), size, width: width)
        Attachment.record(try #require(row.pngData()), named: "crowded-row-\(size)-\(Int(width)).png")
        #expect(row.size.height <= (try image(of: RowWithoutAvatar(thread: crowded), size, width: width)).size.height)
        #expect(row.size.height == (try image(of: InboxRow(thread: thread(snippet: "Hi")), size, width: width)).size.height)
    }

    /// A snippet that just fits the row's full width stays on one line, as it does without the avatar.
    @Test func theSnippetKeepsTheRowsFullWidth() throws {
        let words = Array(repeating: "Friday", count: 20)
        let heights = try (1...20).map { count in
            let snippet = words.prefix(count).joined(separator: " ")
            return (row: try rendered(snippet: snippet, .large).image.size.height,
                    plain: try image(of: RowWithoutAvatar(thread: thread(snippet: snippet)), .large).size.height)
        }
        #expect(heights.allSatisfy { $0.row == $0.plain }, "\(heights)")
        #expect(Set(heights.map(\.row)).count == 2, "The snippets don't cover both one line and two: \(heights)")
    }

    private func thread(snippet: String) -> InboxThread {
        InboxThread(
            id: "t1", subject: "Lunch on Friday", snippet: snippet, senderNames: ["Ada Fernsby"],
            lastMessageDate: Date(timeIntervalSince1970: 1_797_000_000), messageCount: 1, isUnread: true,
            avatarSender: Self.ada)
    }

    private func rendered(snippet: String, _ size: DynamicTypeSize) throws -> (image: UIImage, avatar: CGRect?) {
        let image = try image(of: InboxRow(thread: thread(snippet: snippet)), size)
        return (image, try bounds(of: InitialsAvatar(sender: Self.ada).color, in: image))
    }

    private func image(of view: some View, _ size: DynamicTypeSize, width: CGFloat = 350) throws -> UIImage {
        let renderer = ImageRenderer(content: view.frame(width: width).environment(\.dynamicTypeSize, size))
        renderer.scale = 3
        return try #require(renderer.uiImage)
    }

    /// The box around the pixels in `color`, in points.
    private func bounds(of color: Color, in image: UIImage) throws -> CGRect? {
        let source = try #require(image.cgImage)
        let width = source.width, height = source.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let context = try #require(CGContext(
            data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
        let resolved = color.resolve(in: EnvironmentValues())
        let target = [resolved.red, resolved.green, resolved.blue].map { Int(($0 * 255).rounded()) }
        var box: CGRect?
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 4
                guard (0..<3).allSatisfy({ abs(Int(pixels[i + $0]) - target[$0]) <= 3 }) else { continue }
                let pixel = CGRect(x: x, y: y, width: 1, height: 1)
                box = box?.union(pixel) ?? pixel
            }
        }
        return box.map { $0.applying(CGAffineTransform(scaleX: 1 / image.scale, y: 1 / image.scale)) }
    }
}

/// The inbox row as it was before it had an avatar, to compare heights with.
private struct RowWithoutAvatar: View {
    let thread: InboxThread

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Circle().frame(width: 8, height: 8).padding(.top, 6)
            VStack(alignment: .leading, spacing: 2) {
                Lines(thread: thread)
                Text(thread.snippet).font(.subheadline).lineLimit(2)
            }
        }
    }

    /// The sender and subject lines.
    struct Lines: View {
        let thread: InboxThread

        var body: some View {
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline) {
                    Text(thread.senderNames.joined(separator: ", ")).fontWeight(.semibold).lineLimit(1)
                    if thread.messageCount > 1 { Text("\(thread.messageCount)").font(.footnote) }
                    Spacer()
                    Text(MessageText.listDate(thread.lastMessageDate)).font(.footnote)
                }
                Text(thread.subject).font(.subheadline).fontWeight(.semibold).lineLimit(1)
            }
        }
    }
}
