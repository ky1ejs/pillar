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

    /// A row is as tall as the same row without its avatar, whose snippet wraps at the same width. Where the sender and
    /// subject lines are shorter than the full circle, it shrinks to their height to allow that. In English that is
    /// below the default text size. A device with a language such as Thai or Hindi anywhere in its language list has
    /// taller lines, which can have room for the full circle there too.
    @Test(arguments: [DynamicTypeSize.xSmall, .small, .medium, .large, .accessibility5], [1, 2])
    func theAvatarAddsNoHeight(size: DynamicTypeSize, snippetLines: Int) throws {
        let snippet = snippetLines == 1 ? "Hi" : String(repeating: "Are we still on for Friday? ", count: 10)
        let row = try rendered(snippet: snippet, size)
        let plain = try image(of: RowWithoutAvatar(thread: thread(snippet: snippet)), size)
        let lines = try image(of: RowWithoutAvatar.Lines(thread: thread(snippet: snippet)), size).size.height
        Attachment.record(try #require(row.image.pngData()), named: "inbox-row-\(size)-\(snippetLines).png")
        let circle = try #require(row.avatar, "No avatar in the row")
        let expected = size >= .large ? AvatarView.size : min(AvatarView.size, lines)

        let values = """
            \(size), 350 pt wide, snippet of \(snippetLines): \(row.image.size.height) pt with the avatar, \
            \(plain.size.height) without, sender and subject lines \(lines), circle \(circle)
            """
        expect(row.image.size.height == plain.size.height, "The avatar changes the row's height", values)
        expect(
            abs(circle.width - expected) <= 1 && abs(circle.height - expected) <= 1,
            "The circle isn't \(expected) pt", values)
        expect(circle.maxY <= lines + 0.5, "The avatar reaches the snippet", values)
    }

    /// The circle is as tall as the lines beside it up to its full size, and the layout is always as tall as the lines.
    /// The heights are fixed, since the device's languages set those of text and a test can't: 33 to 40 pt are English
    /// from the smallest to the default text size, and 42 and 45 are small and medium with Thai in the language list.
    @Test(arguments: [33.0, 36, 38, 40, 42, 45, 144])
    func theCircleFitsLinesOfAnyHeight(lines: Double) throws {
        let image = try image(
            of: AvatarBesideLines {
                Color.clear.frame(height: lines)
                AvatarView(sender: Self.ada)
            }, .small)
        let circle = try #require(try bounds(of: InitialsAvatar(sender: Self.ada).color, in: image), "No avatar")
        let expected = min(AvatarView.size, lines)
        let values = "lines \(lines) pt, layout \(image.size.height), circle \(circle)"
        expect(image.size.height == lines, "The layout isn't as tall as its lines", values)
        expect(
            abs(circle.width - expected) <= 1 && abs(circle.height - expected) <= 1,
            "The circle isn't \(expected) pt", values)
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
        let plain = try image(of: RowWithoutAvatar(thread: crowded), size, width: width)
        let short = try image(of: InboxRow(thread: thread(snippet: "Hi")), size, width: width)
        let values = """
            \(size), \(width) pt wide, date \(MessageText.listDate(crowded.lastMessageDate)): \(row.size.height) pt with \
            the avatar, \(plain.size.height) without, \(short.size.height) with a short sender
            """
        expect(row.size.height <= plain.size.height, "The avatar makes a crowded row taller", values)
        expect(row.size.height == short.size.height, "A crowded row is taller than a short one", values)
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

    // MARK: A domain icon

    /// A row whose avatar sender's newest message passed DMARC shows the domain's icon once it is on disk, in the same
    /// circle, so the row's height stays. One that didn't pass, or whose verdict is unknown, shows initials.
    @Test func onlyVerifiedMailShowsItsDomainsIcon() async throws {
        let store = try MailStore.inMemory()
        let folder = FileManager.default.temporaryDirectory.appending(path: "RowIcon-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let icons = DomainIcons(
            store: store,
            fetcher: DomainIconFetcher(
                transport: RecordingSites { _ in .image(TestIcon.png(180, 180)) }, trackers: TrackerHosts([])),
            folder: folder, isOnline: { true })
        func row(_ verdict: DMARCVerdict, from sender: EmailAddress = Self.ada) throws -> UIImage {
            var thread = thread(snippet: "Hi")
            thread.avatarSender = sender
            thread.avatarVerdict = verdict
            return try image(of: InboxRow(thread: thread).environment(\.domainIcons, icons), .large)
        }
        let initials = InitialsAvatar(sender: Self.ada).color, iconColor = Color(TestIcon.color)

        let before = try row(.pass)
        #expect(try bounds(of: initials, in: before) != nil && bounds(of: iconColor, in: before) == nil)

        try store.apply(SyncBatch(messages: [Message(
            id: "m1", threadID: "t1", internalDate: .now, labelIDs: [PillarStore.Label.inboxID], snippet: "",
            headers: MessageHeaders(subject: "", from: Self.ada), dmarcVerdict: .pass)]))
        icons.opened(try store.recordOpenedDomains(messageIDs: ["m1"], at: .now) { _ in false })
        // Until a deadline rather than for a count of tries: the walk shares the main actor with the suite's other
        // tests, which render rows in parallel, and on a loaded 3-core runner 500 tries of 10 ms ended before it did.
        var icon: UIImage?
        let deadline = ContinuousClock.now + .seconds(30)
        while icon == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
            icon = await icons.icon(for: "example.com")
        }
        #expect(icon != nil, "The icon never came")

        let after = try row(.pass)
        Attachment.record(try #require(after.pngData()), named: "inbox-row-domain-icon.png")
        let circle = try #require(try bounds(of: iconColor, in: after), "The row shows no icon")
        let old = try #require(try bounds(of: initials, in: before))
        let values = "icon \(circle), initials \(old), rows \(after.size.height) and \(before.size.height) pt"
        expect(try bounds(of: initials, in: after) == nil, "The initials still show", values)
        expect(
            abs(circle.midX - old.midX) <= 1 && abs(circle.midY - old.midY) <= 1 && abs(circle.width - old.width) <= 2.5,
            "The icon isn't in the initials' circle", values)
        expect(after.size.height == before.size.height, "The icon changes the row's height", values)

        // Another person at the domain shows it too.
        #expect(try bounds(of: iconColor, in: row(.pass, from: EmailAddress(address: "Bruno@Example.com"))) != nil)
        for verdict in [DMARCVerdict.notPass, .unknown] {
            let image = try row(verdict)
            #expect(try bounds(of: iconColor, in: image) == nil, "\(verdict)")
            #expect(try bounds(of: initials, in: image) != nil, "\(verdict)")
        }
        let elsewhere = EmailAddress(name: "Ada", address: "ada@example.net")
        #expect(await icons.icon(for: "example.net") == nil)
        #expect(try bounds(of: iconColor, in: row(.pass, from: elsewhere)) == nil, "Another company's mail shows it")
    }

    /// Expects `condition`, and on a failure also attaches the message as text. CI's log leaves out the message of a
    /// failed parameterized test, but `scripts/test-ios` prints every text attachment.
    private func expect(
        _ condition: Bool, _ problem: String, _ values: String, sourceLocation: SourceLocation = #_sourceLocation
    ) {
        let message = "\(problem): \(values); languages \(Locale.preferredLanguages), locale \(Locale.current.identifier)"
        #expect(condition, "\(message)", sourceLocation: sourceLocation)
        if !condition { Attachment.record(message, named: "failure.txt", sourceLocation: sourceLocation) }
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

/// The inbox row as it was before it had an avatar, to compare heights with, but with its count and date on one line, as
/// decision 0098 has them. They wrapped at the largest text sizes, and a date of an earlier year is a long one, so with
/// them wrapping the heights would stop matching at New Year.
struct RowWithoutAvatar: View {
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
                    if thread.messageCount > 1 {
                        Text("\(thread.messageCount)").font(.footnote).lineLimit(1).minimumScaleFactor(0.4)
                    }
                    Spacer()
                    Text(MessageText.listDate(thread.lastMessageDate)).font(.footnote).lineLimit(1).minimumScaleFactor(0.4)
                }
                Text(thread.subject).font(.subheadline).fontWeight(.semibold).lineLimit(1)
            }
        }
    }
}
