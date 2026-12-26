import PillarStore
import PillarSync
import SwiftUI
import Testing
import UIKit
@testable import Pillar

/// The avatar in a rendered thread message's header, found by its circle's colour.
@MainActor
struct ThreadAvatarTests {
    private static let ada = EmailAddress(name: "Ada Fernsby", address: "ada@example.com")
    private static let bruno = EmailAddress(name: "Bruno Quill", address: "bruno@example.com")
    private static let me = EmailAddress(name: "Sam Tester", address: "sam@example.com")

    /// Three messages: two senders, then the account's own address.
    private static let senders = [ada, bruno, me]

    private func message(from sender: EmailAddress, to: [EmailAddress] = [me], cc: [EmailAddress] = []) -> Message {
        Message(
            id: "m", threadID: "t", internalDate: Date(timeIntervalSince1970: 1_797_000_000), labelIDs: [],
            snippet: "", headers: MessageHeaders(subject: "Lunch", from: sender, to: to, cc: cc))
    }

    /// Every message of a thread, as `MessageView`s, has a 40 pt circle at its leading edge, Sam's own included.
    @Test(arguments: DynamicTypeSize.allCases)
    func everyMessageHasAnAvatarAtTheLeadingEdge(size: DynamicTypeSize) throws {
        let thread = ThreadModel(threadID: "t", store: try MailStore.inMemory(), attachments: FakeAttachmentCache())
        let all = try image(of: VStack(alignment: .leading) {
            ForEach(Self.senders, id: \.address) { sender in
                MessageView(
                    item: ThreadMessage(message: message(from: sender, cc: [Self.bruno]), bodyParts: []),
                    attachments: thread.attachments, opener: thread.opener)
            }
        }, size)
        for sender in Self.senders {
            let circle = try #require(try bounds(of: InitialsAvatar(sender: sender).color, in: all), "No avatar for \(sender.name)")
            let values = "\(size), \(sender.name): circle \(circle), thread \(all.size)"
            #expect(abs(circle.width - AvatarView.size) <= 1 && abs(circle.height - AvatarView.size) <= 1, "\(values)")
            #expect(circle.minX <= 1, "The avatar isn't at the leading edge: \(values)")
        }
    }

    /// The header keeps every line of its text, whatever the size, and the avatar stays 40 pt at the largest size.
    /// The header is as tall as plain `Text`s of the same strings and fonts stacked beside the avatar (measured in this
    /// run), or as the avatar if taller, so a name cut short by `.lineLimit(1)` fails.
    @Test(arguments: [DynamicTypeSize.large, .accessibility5])
    func theHeadersTextIsWholeBesideTheAvatar(size: DynamicTypeSize) throws {
        let long = message(
            from: EmailAddress(name: "Bartholomew Quillfeather-Fernsby", address: "bartholomew.quillfeather@example.com"),
            to: [Self.ada, Self.me], cc: [Self.bruno])
        let header = try image(of: MessageHeader(message: long), size)
        let from = long.headers.from
        let lines = try image(of: VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(from.displayName).font(.headline)
                Spacer()
                Text(long.internalDate.formatted(date: .abbreviated, time: .shortened)).font(.footnote)
            }
            Text(from.address).font(.footnote)
            Text("To: \(MessageText.names(long.headers.to))").font(.footnote)
            Text("Cc: \(MessageText.names(long.headers.cc))").font(.footnote)
        }, size, width: 350 - AvatarView.size - 12)
        let values = "\(size): header \(header.size.height) pt, whole text \(lines.size.height) pt"
        #expect(header.size.height == max(lines.size.height, AvatarView.size), "The header isn't as tall as its whole text or the avatar: \(values)")
        let circle = try #require(try bounds(of: InitialsAvatar(sender: long.headers.from).color, in: header))
        #expect(abs(circle.width - AvatarView.size) <= 1 && abs(circle.height - AvatarView.size) <= 1, "\(values), circle \(circle)")
    }

    /// The same address and name give the same circle in the thread and in an inbox row: both draw `AvatarView`,
    /// which reads `InitialsAvatar`, so the circle's colour and the letters on it match pixel for pixel.
    @Test func theThreadAndTheInboxDrawTheSameCircle() throws {
        for sender in Self.senders {
            let header = try image(of: MessageHeader(message: message(from: sender)), .large)
            let row = try image(
                of: InboxRow(thread: InboxThread(
                    id: "t", subject: "Lunch", snippet: "Hi", senderNames: [sender.name], lastMessageDate: Date(timeIntervalSince1970: 1_797_000_000),
                    messageCount: 1, isUnread: false, avatarSender: sender)), .large)
            let color = InitialsAvatar(sender: sender).color
            let inThread = try #require(try bounds(of: color, in: header))
            let inRow = try #require(try bounds(of: color, in: row))
            #expect(inThread.size == inRow.size, "\(sender.name): thread \(inThread), row \(inRow)")
            // The two sit at different fractions of a point, so their edges and letters differ by a few pixels at most.
            let a = try letterPixels(of: header, in: inThread), b = try letterPixels(of: row, in: inRow)
            #expect(a > 50 && abs(a - b) * 20 <= a, "\(sender.name): letter pixels \(a) in the thread, \(b) in the row")
        }
        #expect(InitialsAvatar(sender: Self.ada) == InitialsAvatar(sender: EmailAddress(name: "Ada Fernsby", address: "ada@example.com")))
    }

    /// Heights at the default and the largest sizes, with and without the avatar, for a message with and without a
    /// separate address line. Records them; the header may only be as tall as its lines or the avatar.
    @Test(arguments: [DynamicTypeSize.large, .accessibility5], [true, false])
    func headerHeights(size: DynamicTypeSize, withAddressLine: Bool) throws {
        let sender = withAddressLine ? Self.ada : EmailAddress(address: "ada@example.com")
        let msg = message(from: sender)
        let with = try image(of: MessageHeader(message: msg), size).size.height
        let without = try image(of: MessageHeader(message: msg).lines, size, width: 350 - AvatarView.size - 12).size.height
        let alone = try image(of: MessageHeader(message: msg).lines, size).size.height
        let values = "\(size), address line \(withAddressLine): \(with) pt with the avatar, \(without) pt lines beside it, \(alone) pt lines alone at full width"
        // Which line wraps: the name and date row, or the To line, at each width.
        let row = { (width: CGFloat) throws -> CGFloat in
            try image(of: HStack(alignment: .firstTextBaseline) {
                Text(sender.displayName).font(.headline)
                Spacer()
                Text(msg.internalDate.formatted(date: .abbreviated, time: .shortened)).font(.footnote)
            }, size, width: width).size.height
        }
        let toLine = { (width: CGFloat) throws -> CGFloat in
            try image(of: Text("To: \(MessageText.names(msg.headers.to))").font(.footnote), size, width: width).size.height
        }
        let narrow = 350 - AvatarView.size - 12
        let wraps = "name and date row \(try row(350)) pt at 350 pt wide, \(try row(narrow)) pt at \(narrow); To line \(try toLine(350)) pt, \(try toLine(narrow)) pt"
        Attachment.record("\(values); \(wraps)", named: "header-heights.txt")
        #expect(with == max(without, AvatarView.size), "\(values)")
    }

    // MARK: A domain icon

    /// Three people at one company, in one opened thread: a message that passed DMARC, one that didn't and one whose
    /// verdict is unknown. Only the first gets the domain's icon, in its circle, and it gets it while the thread is up,
    /// once the site has answered. In a later launch the icon comes from disk with no request (decision 0106).
    @Test func onlyAMessageThatPassedShowsItsDomainsIcon() async throws {
        let store = try MailStore.inMemory()
        let folder = FileManager.default.temporaryDirectory.appending(path: "ThreadIcon-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let verdicts = [DMARCVerdict.pass, .notPass, .unknown]
        try store.apply(SyncBatch(messages: zip(Self.senders, verdicts).enumerated().map { index, message in
            Message(
                id: "m\(index)", threadID: "t", internalDate: Date(timeIntervalSince1970: 1_797_000_000 + Double(index)),
                labelIDs: [PillarStore.Label.inboxID], snippet: "",
                headers: MessageHeaders(subject: "Lunch", from: message.0, to: [Self.me]), dmarcVerdict: message.1)
        }))
        let (gate, release) = AsyncStream<Void>.makeStream()
        let sites = RecordingSites { _ in
            for await _ in gate { break }
            return .image(TestIcon.png(180, 180))
        }
        func icons() -> DomainIcons {
            DomainIcons(store: store, fetcher: DomainIconFetcher(transport: sites, trackers: TrackerHosts([])),
                        folder: folder, isOnline: { true })
        }
        let iconColor = Color(TestIcon.color)
        let colors = Self.senders.map { InitialsAvatar(sender: $0).color }

        let first = try OpenThread(store: store, icons: icons())
        defer { first.close() }
        let before = try await first.image { _ in !sites.requests.isEmpty }
        #expect(sites.urls == ["https://example.com/apple-touch-icon.png"])
        #expect(try bounds(of: iconColor, in: before) == nil)
        let circles = try colors.map { try #require(try bounds(of: $0, in: before), "A message shows no initials") }

        release.yield()
        let after = try await first.image { try bounds(of: iconColor, in: $0) != nil }
        Attachment.record(try #require(after.pngData()), named: "thread-domain-icon.png")
        let icon = try #require(try bounds(of: iconColor, in: after), "The open thread never showed the icon")
        #expect(
            abs(icon.midX - circles[0].midX) <= 1 && abs(icon.midY - circles[0].midY) <= 1
                && abs(icon.width - circles[0].width) <= 2.5 && abs(icon.height - circles[0].height) <= 2.5,
            "The icon \(icon) isn't in the initials' circle \(circles[0]), or shows beside another message")
        #expect(try bounds(of: colors[0], in: after) == nil, "The passing message still shows initials")
        #expect(try bounds(of: colors[1], in: after) == circles[1], "The message that didn't pass")
        #expect(try bounds(of: colors[2], in: after) == circles[2], "The message with no verdict")

        let relaunched = try OpenThread(store: store, icons: icons())
        defer { relaunched.close() }
        let again = try await relaunched.image { try bounds(of: iconColor, in: $0) != nil }
        #expect(try bounds(of: iconColor, in: again) == icon)
        #expect(sites.requests.count == 1)
    }

    /// A sender whose own domain passed puts a company's address inside theirs, with the character the store's row
    /// joins its fields with. Neither their row nor their thread shows the company's icon.
    @Test(arguments: ["x@example.com\u{1F}_@sender.example", "\"x@example.com\u{1F}\"@sender.example"])
    func anAddressInsideAnAddressBorrowsNoIcon(address: String) async throws {
        let store = try MailStore.inMemory()
        let folder = FileManager.default.temporaryDirectory.appending(path: "BorrowedIcon-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let sender = EmailAddress(name: "Example", address: address)
        func stored(_ id: String, from: EmailAddress) -> Message {
            Message(id: id, threadID: id, internalDate: Date(timeIntervalSince1970: 1_797_000_000),
                    labelIDs: [PillarStore.Label.inboxID], snippet: "",
                    headers: MessageHeaders(subject: "Lunch", from: from, to: [Self.me]), dmarcVerdict: .pass)
        }
        try store.apply(SyncBatch(messages: [stored("real", from: Self.ada), stored("t", from: sender)]))
        let sites = RecordingSites { $0.host() == "example.com" ? .image(TestIcon.png(180, 180)) : .missing }
        let icons = DomainIcons(store: store, fetcher: DomainIconFetcher(transport: sites, trackers: TrackerHosts([])),
                                folder: folder, isOnline: { true })
        icons.opened(try store.recordOpenedDomains(messageIDs: ["real"], at: .now) { _ in false })
        for _ in 0..<500 where icons.version == 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await icons.icon(for: "example.com") != nil)

        func row(_ id: String) throws -> UIImage {
            let thread = try #require(try store.threadRows(ids: [id]).first)
            return try image(of: InboxRow(thread: thread).environment(\.domainIcons, icons), .large)
        }
        let iconColor = Color(TestIcon.color), initials = InitialsAvatar(sender: sender).color
        #expect(try bounds(of: iconColor, in: row("real")) != nil)
        #expect(try bounds(of: iconColor, in: row("t")) == nil, "The row shows the company's icon")

        let thread = try OpenThread(store: store, icons: icons)
        defer { thread.close() }
        let opened = try await thread.image { _ in sites.urls.contains("https://sender.example/favicon.ico") }
        #expect(try bounds(of: initials, in: opened) != nil)
        #expect(try bounds(of: iconColor, in: opened) == nil, "The thread shows the company's icon")
    }

    /// Mail from a company's subdomain that has no site of its own (decision 0109): the opened thread shows the main
    /// domain's icon beside the message that passed and initials beside the one that didn't, and so do their rows. A
    /// verified sender at another subdomain, whose mail wasn't opened, keeps initials.
    @Test func aSubdomainsMailShowsItsMainDomainsIcon() async throws {
        let store = try MailStore.inMemory()
        let folder = FileManager.default.temporaryDirectory.appending(path: "SubdomainIcon-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let shop = EmailAddress(name: "Ada Shop", address: "hello@news.shop.example")
        let forger = EmailAddress(name: "Bruno Shop", address: "hello@news.shop.example")
        let other = EmailAddress(name: "Cleo Shop", address: "hello@mail.shop.example")
        func stored(_ id: String, _ thread: String, from: EmailAddress, _ verdict: DMARCVerdict, at seconds: Double) -> Message {
            Message(id: id, threadID: thread, internalDate: Date(timeIntervalSince1970: 1_797_000_000 + seconds),
                    labelIDs: [PillarStore.Label.inboxID], snippet: "",
                    headers: MessageHeaders(subject: "Sale", from: from, to: [Self.me]), dmarcVerdict: verdict)
        }
        try store.apply(SyncBatch(messages: [
            stored("m0", "t", from: shop, .pass, at: 0), stored("m1", "t", from: forger, .notPass, at: 1),
            stored("m2", "passed", from: shop, .pass, at: 2), stored("m3", "forged", from: forger, .notPass, at: 3),
            stored("m4", "other", from: other, .pass, at: 4),
        ]))
        let sites = RecordingSites { url in
            guard url.host() == "shop.example" else { throw URLError(.cannotFindHost) }
            return .image(TestIcon.png(180, 180))
        }
        let icons = DomainIcons(store: store, fetcher: DomainIconFetcher(transport: sites, trackers: TrackerHosts([])),
                                folder: folder, isOnline: { true })
        let iconColor = Color(TestIcon.color)

        let thread = try OpenThread(store: store, icons: icons)
        defer { thread.close() }
        let opened = try await thread.image { try bounds(of: iconColor, in: $0) != nil }
        Attachment.record(try #require(opened.pngData()), named: "thread-subdomain-icon.png")
        let icon = try #require(try bounds(of: iconColor, in: opened), "The thread never showed the icon")
        let initials = try #require(try bounds(of: InitialsAvatar(sender: forger).color, in: opened))
        #expect(icon.maxY <= initials.minY, "The icon \(icon) isn't beside the first message, above \(initials)")
        #expect(sites.urls == ["https://news.shop.example/apple-touch-icon.png", "https://shop.example/apple-touch-icon.png"])

        func rowShowsIcon(_ id: String) throws -> Bool {
            let thread = try #require(try store.threadRows(ids: [id]).first)
            let row = try image(of: InboxRow(thread: thread).environment(\.domainIcons, icons), .large)
            Attachment.record(try #require(row.pngData()), named: "row-subdomain-\(id).png")
            return try bounds(of: iconColor, in: row) != nil
        }
        #expect(try rowShowsIcon("passed"))
        #expect(try !rowShowsIcon("forged"))
        #expect(await icons.icon(for: "mail.shop.example") == nil)
        #expect(try !rowShowsIcon("other"), "The icon shows before the sender's mail was opened")
        #expect(sites.requests.count == 2)
    }

    /// `ThreadView` in a window, as the app shows it.
    @MainActor
    private final class OpenThread {
        private let host: ImageHost

        init(store: MailStore, icons: DomainIcons) throws {
            host = try ImageHost()
            let model = ThreadModel(
                threadID: "t", store: store, attachments: FakeAttachmentCache(), domainIcons: icons)
            host.window.rootViewController = UIHostingController(
                rootView: NavigationStack { ThreadView(model: model) }
                    .environment(\.scenePhase, .active).environment(\.domainIcons, icons))
        }

        func close() { host.close() }

        /// The window as drawn once `accept` takes it, or after about 5 seconds.
        func image(until accept: (UIImage) throws -> Bool) async throws -> UIImage {
            let window = host.window
            let format = UIGraphicsImageRendererFormat()
            format.scale = 2
            format.preferredRange = .standard
            var image = UIImage()
            for _ in 0..<50 {
                try await Task.sleep(for: .milliseconds(100))
                image = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in
                    window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
                }
                if try accept(image) { break }
            }
            return image
        }
    }

    private func image(of view: some View, _ size: DynamicTypeSize, width: CGFloat = 350) throws -> UIImage {
        let renderer = ImageRenderer(content: view.frame(width: width).environment(\.dynamicTypeSize, size))
        renderer.scale = 3
        return try #require(renderer.uiImage)
    }

    private func pixelBuffer(_ image: UIImage) throws -> (data: [UInt8], width: Int, height: Int) {
        let source = try #require(image.cgImage)
        let width = source.width, height = source.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let context = try #require(CGContext(
            data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
        return (pixels, width, height)
    }

    /// The pixels of `box` (points) in the colour of the initials.
    private func letterPixels(of image: UIImage, in box: CGRect) throws -> Int {
        let (data, width, _) = try pixelBuffer(image)
        let resolved = InitialsAvatar.foreground.resolve(in: EnvironmentValues())
        let target = [resolved.red, resolved.green, resolved.blue].map { Int(($0 * 255).rounded()) }
        var count = 0
        for y in Int((box.minY * image.scale).rounded())..<Int((box.maxY * image.scale).rounded()) {
            for x in Int((box.minX * image.scale).rounded())..<Int((box.maxX * image.scale).rounded()) {
                let i = (y * width + x) * 4
                if (0..<3).allSatisfy({ abs(Int(data[i + $0]) - target[$0]) <= 20 }) { count += 1 }
            }
        }
        return count
    }

    /// The box around the pixels in `color`, in points.
    private func bounds(of color: Color, in image: UIImage) throws -> CGRect? {
        let (pixels, width, height) = try pixelBuffer(image)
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
