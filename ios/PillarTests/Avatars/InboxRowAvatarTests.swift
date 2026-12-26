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

    private func rendered(snippet: String, _ size: DynamicTypeSize) throws -> (image: UIImage, avatar: CGRect?) {
        let thread = InboxThread(
            id: "t1", subject: "Lunch on Friday", snippet: snippet, senderNames: ["Ada Fernsby"],
            lastMessageDate: Date(timeIntervalSince1970: 1_797_000_000), messageCount: 1, isUnread: true,
            avatarSender: Self.ada)
        let renderer = ImageRenderer(content: InboxRow(thread: thread).frame(width: 350).environment(\.dynamicTypeSize, size))
        renderer.scale = 2
        let image = try #require(renderer.uiImage)
        return (image, try bounds(of: InitialsAvatar(sender: Self.ada).color, in: image))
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
