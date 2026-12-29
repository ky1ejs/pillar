import Foundation
import GRDB
import MailFeature
import PillarContacts
import SwiftUI
import Synchronization
import Testing
import UIKit
@testable import Pillar
@testable import PillarAvatars
@testable import PillarStore
@testable import PillarSync

/// The companies' pictures end to end, on the fake-data mode's `companies` mailbox, sites, logo records and Contacts: what
/// each row shows, and all that is asked for it (decisions 0131, 0135, 0155, 0157 and 0161). In `MailModelTests`, which runs
/// alone, since these switch the fake's one mode for the whole process.
extension MailModelTests {
    /// The fake-data mode's sites and logo records, with every request and every name looked up in DNS written down. The
    /// app's own `CompanyLogoDNS` makes the names and reads the records. `example` is a top-level domain to it here, as it
    /// isn't on the app's list.
    private final class WatchedCompanies: RemoteImageTransport {
        private let recorded = Mutex<(names: [String], requests: [URLRequest])>(([], []))
        private let sites = FakeDomainIconTransport(arguments: [])

        var names: [String] { recorded.withLock { $0.names } }
        var requests: [URLRequest] { recorded.withLock { $0.requests } }
        var urls: [String] { requests.compactMap { $0.url?.absoluteString } }

        func open(_ request: URLRequest, trackers: TrackerHosts) async throws
            -> (response: URLResponse, body: AsyncThrowingStream<Data, any Error>) {
            recorded.withLock { $0.requests.append(request) }
            return try await sites.open(request, trackers: trackers)
        }

        var records: CompanyLogoDNS {
            CompanyLogoDNS(suffixes: { PublicSuffixList(text: "com\nexample\n") }) { [self] name in
                recorded.withLock { $0.names.append(name) }
                let domain = name.replacing("default._bimi.", with: "").dropLast()
                guard let url = try await FakeCompanyLogos().logoURL(for: String(domain)) else { return [] }
                let text = Array("v=BIMI1; l=\(url.absoluteString)".utf8)
                return [[UInt8(text.count)] + text]
            }
        }
    }

    /// The app as a launch on `folder` makes it, in use.
    private func launch(in folder: URL, _ companies: WatchedCompanies) throws -> MailModel {
        let mail = AppEnvironment.mail(
            storeURL: folder.appending(path: "Mail.sqlite"),
            client: GmailClient(
                tokens: FixedToken(), baseURL: FakeGmailServer.baseURL, session: FakeGmailServer.start(.companies)),
            accountID: { "sam" },
            attachmentsFolder: folder.appending(path: "Attachments"), draftURL: folder.appending(path: "Draft.json"),
            contacts: FakeContacts(access: .allowed),
            iconFetcher: DomainIconFetcher(transport: companies), logoRecords: companies.records, isOnline: { true })
        try #require(mail.domainIcons).isActive = true
        return mail
    }

    private func withFolder(_ body: (URL) async throws -> Void) async throws {
        defer { FakeGmailServer.serve(.offline) }
        let folder = FileManager.default.temporaryDirectory.appending(path: "Companies-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try await body(folder)
    }

    /// Each picture by a colour that fills most of it and is in no other.
    private static let pictures: KeyValuePairs<String, Color> = [
        "Tidewell's logo": color(0x123C69), "Marrowby's logo": color(0xE8E2D0),
        "Fernway's icon": color(0x26547C), "Gazette's icon": color(0x2F9D57),
        "Brackenbury's icon": color(0x6A3FA0), "Quillfeather's JPEG": color(0xC1567A),
        "Rosa's photo": color(0xFF9628), "the icon kept from before": TestIcon.color,
        // Tidewell's initials have the colour of Noor's, and would show as two of hers.
        "Gazette's initials": initials("news@gazette.example.com"),
        "Marrowby's initials": initials("prizes@marrowby.example"),
        "Noor's initials": initials("noor@example.gmail.com"),
        "Fernway's or Brackenbury's initials": initials("hello@news.fernway.example"),
        "Quillfeather's or Rosa's initials": initials("letters@post.quillfeather.example"),
    ]

    /// The app and `PillarAvatars` each have a `Color(hex:)`, and this file sees both.
    private static func color(_ hex: UInt32) -> Color {
        Color(.sRGB, red: Double(hex >> 16) / 255, green: Double(hex >> 8 & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }

    private static func initials(_ address: String) -> Color { DrawnInitials(sender: EmailAddress(address: address)).color }

    /// What the rows show from the top, as the `companies` mailbox has them, before any is opened.
    private static let rows = [
        "Tidewell's logo", "Fernway's icon", "Gazette's initials", "Brackenbury's icon", "Quillfeather's JPEG",
        "Marrowby's initials", "Noor's initials", "Rosa's photo",
    ]
    private static let rowsOnceOpened = rows.map { $0 == "Gazette's initials" ? "Gazette's icon" : $0 }

    /// A view of the mail in a window tall enough for all eight rows.
    @MainActor
    private struct Shown {
        let host: ImageHost

        init(_ view: some View, _ mail: MailModel) throws {
            host = try ImageHost()
            host.window.frame = CGRect(x: 0, y: 0, width: 390, height: 1_200)
            host.window.rootViewController = UIHostingController(rootView: NavigationStack { view }
                .environment(\.scenePhase, .active).environment(\.contactPhotos, mail.contactPhotos)
                .environment(\.domainIcons, mail.domainIcons))
        }

        func draw() throws -> UIImage {
            host.window.layoutIfNeeded()
            let format = UIGraphicsImageRendererFormat()
            (format.scale, format.preferredRange) = (1, .standard)
            return UIGraphicsImageRenderer(bounds: host.window.bounds, format: format).image { _ in
                host.window.drawHierarchy(in: host.window.bounds, afterScreenUpdates: true)
            }
        }

        /// The avatars' pictures, from the top. One that is there more than once says so. Reads the drawing once, since the
        /// lookups it waits for need the main thread too.
        func avatars() throws -> [String] {
            let drawing = try #require(draw().cgImage), width = drawing.width
            var bytes = [UInt8](repeating: 0, count: width * drawing.height * 4)
            try #require(CGContext(
                data: &bytes, width: width, height: drawing.height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                .draw(drawing, in: CGRect(x: 0, y: 0, width: width, height: drawing.height))
            let pictures = MailModelTests.pictures.map { name, color in
                let color = color.resolve(in: EnvironmentValues())
                return (name: name, rgb: [color.red, color.green, color.blue].map { Int(($0 * 255).rounded()) })
            }
            var pixels = pictures.map { _ in [Int]() }
            for pixel in 0..<bytes.count / 4 {
                let red = Int(bytes[pixel * 4]), green = Int(bytes[pixel * 4 + 1]), blue = Int(bytes[pixel * 4 + 2])
                // Paper, text and lines are grey, and no picture's colour is.
                if red == green, green == blue { continue }
                for (index, picture) in pictures.enumerated()
                where abs(red - picture.rgb[0]) <= 3 && abs(green - picture.rgb[1]) <= 3 && abs(blue - picture.rgb[2]) <= 3 {
                    pixels[index].append(pixel)
                }
            }
            // Each fills about half or more of its 40-point circle, whose area is 1,257 square points. Text has none of the
            // colours in such numbers. The middle pixel tells the circle's place, whatever stray one another picture has.
            return zip(pictures, pixels).filter { $1.count > 500 }.sorted { $0.1[$0.1.count / 2] < $1.1[$1.1.count / 2] }
                .map { $1.count <= 1_257 ? $0.name : "\($0.name) more than once" }
        }

        func waitFor(_ expected: [String], _ name: String) async throws {
            try await wait(name, seen: { "It shows \((try? avatars()) ?? [])" }) { (try? avatars()) == expected }
            Attachment.record(try #require(draw().pngData()), named: "companies-\(name).png")
        }
    }

    /// Long enough for a request that shouldn't happen to have happened.
    private func settle() async throws { try await Task.sleep(for: .milliseconds(500)) }

    private func openedDomains(in store: MailStore) throws -> [String] {
        try store.reader.read { try String.fetchAll($0, sql: "SELECT domain FROM openedDomain ORDER BY domain") }
    }

    /// The names looked up and the URLs asked for the mailbox with nothing opened, sorted.
    private static let names = ["brackenbury.example", "example.com", "fernway.example", "quillfeather.example", "tidewell.example"]
        .map { "default._bimi.\($0)." }
    private static let urls = [
        // A logo the app refuses, and then the icon.
        "https://brackenbury.example/apple-touch-icon.png",
        // Hollow Lane Gazette's main domain has nothing.
        "https://example.com/", "https://example.com/apple-touch-icon.png", "https://example.com/favicon.ico",
        "https://fernway.example/apple-touch-icon.png",
        "https://files.example.com/brackenbury/logo.svg", "https://files.example.com/tidewell/logo.svg",
        // Its page names the icon at a host below it.
        "https://images.quillfeather.example/files/book.jpg?width=180",
        "https://quillfeather.example/", "https://quillfeather.example/apple-touch-icon.png",
        "https://quillfeather.example/favicon.ico",
    ]

    /// Every kind of sender from a new inbox to a relaunch: each row's picture with nothing opened, and then the company's
    /// whose icon is only at the subdomain it writes from, once its thread is opened. Along the way, exactly these names
    /// are looked up and these URLs asked, each once. The company whose mail failed the check has a logo, and is never
    /// asked for it. Nor is anybody by a scroll, a search or a relaunch.
    @Test func eachCompanyShowsItsPictureAndIsAskedOnce() async throws {
        try await withFolder { folder in
            let companies = WatchedCompanies()
            let mail = try launch(in: folder, companies)
            await mail.refresh()
            let inbox = try Shown(InboxView(mail: mail), mail)
            defer { inbox.host.close() }
            try await inbox.waitFor(Self.rows, "nothing-opened")
            try await settle()
            #expect(try inbox.avatars() == Self.rows)
            #expect(companies.names.sorted() == Self.names)
            #expect(companies.urls.sorted() == Self.urls)
            #expect(try openedDomains(in: mail.store).isEmpty)

            // Short enough to scroll.
            inbox.host.window.frame.size.height = 400
            inbox.host.window.layoutIfNeeded()
            let list = try #require(Self.list(in: inbox.host.window), "The inbox has no list")
            let end = list.contentSize.height + list.adjustedContentInset.bottom - list.bounds.height
            try #require(end > 200, "The inbox doesn't scroll")
            for y in [end / 2, end, 0] {
                list.contentOffset.y = y
                list.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(100))
            }
            mail.search.setEditing(true)
            mail.search.text = "workshop"
            try await wait("the search") { Set(mail.search.results.map(\.id)) == ["t-icon", "t-contact"] }
            try await settle()
            #expect(companies.names.count == Self.names.count, "A scroll or a search looked a name up")
            #expect(companies.urls.count == Self.urls.count, "A scroll or a search asked a site")
            mail.search.text = ""
            mail.search.setEditing(false)
            inbox.host.window.frame.size.height = 1_200

            let thread = try Shown(ThreadView(model: mail.thread(for: ThreadRoute(threadID: "t-subdomain"))), mail)
            defer { thread.host.close() }
            try await thread.waitFor(["Gazette's icon"], "opened")
            try await inbox.waitFor(Self.rowsOnceOpened, "one-opened")
            try await settle()
            #expect(companies.names.count == Self.names.count, "The open looked a name up")
            #expect(Array(companies.urls.dropFirst(Self.urls.count)) == ["https://gazette.example.com/apple-touch-icon.png"])
            #expect(try openedDomains(in: mail.store) == ["gazette.example.com"])

            for request in companies.requests {
                let url = try #require(request.url)
                #expect(request.httpMethod == "GET" && request.httpBody == nil && !request.httpShouldHandleCookies, "\(url)")
                #expect(url.scheme == "https" && url.user() == nil && url.password() == nil, "\(url)")
                // No `Cookie`, `Authorization` or `Referer`, and nothing that names the app.
                #expect(request.allHTTPHeaderFields == [
                    "User-Agent": "Mozilla/5.0", "Accept-Encoding": "identity",
                    "Accept": url.absoluteString.hasSuffix(".example/") || url.absoluteString == "https://example.com/"
                        ? "text/html" : "image/*",
                ], "\(url)")
            }

            let later = WatchedCompanies()
            let relaunched = try launch(in: folder, later)
            await relaunched.refresh()
            let again = try Shown(InboxView(mail: relaunched), relaunched)
            defer { again.host.close() }
            try await again.waitFor(Self.rowsOnceOpened, "relaunched")
            let reopened = try Shown(ThreadView(model: relaunched.thread(for: ThreadRoute(threadID: "t-subdomain"))), relaunched)
            defer { reopened.host.close() }
            try await reopened.waitFor(["Gazette's icon"], "opened-again")
            try await settle()
            #expect(later.names.isEmpty && later.urls.isEmpty, "The relaunched app asked \(later.names) and \(later.urls)")
        }
    }

    private static func list(in view: UIView) -> UIScrollView? {
        (view as? UICollectionView) ?? view.subviews.lazy.compactMap(list).first
    }

    // MARK: The update

    /// The store and icons as main at 7564501 left them, whose newest migration was `Schema.iconHosts`. One of its inbox
    /// mails has a verdict, as it was opened. Its walks asked the sender's domain first and then the main domain: Tidewell's
    /// and Quillfeather's found nothing at either, and Fernway's an icon at its main domain. A later version, whose newest
    /// migration was `Schema.homePages`, then looked Brackenbury up three times for the inbox, the last an hour ago, before it
    /// could read the icon that is there now. It keeps that there is none.
    private func fillAsBeforeTheUpdate(_ folder: URL) async throws {
        // The mailbox as a sync stores it, for its rows.
        let synced = folder.appending(path: "Synced.sqlite")
        let engine = SyncEngine(
            client: GmailClient(
                tokens: FixedToken(), baseURL: FakeGmailServer.baseURL, session: FakeGmailServer.start(.companies)),
            store: try MailStore(url: synced))
        try await engine.sync()
        await engine.sendAsRefreshEnded()

        let queue = try DatabaseQueue(path: folder.appending(path: "Mail.sqlite").path(percentEncoded: false))
        try Schema.migrator.migrate(queue, upTo: Schema.iconHosts)
        try await queue.writeWithoutTransaction { db in
            try db.execute(sql: "ATTACH ? AS synced", arguments: [synced.path(percentEncoded: false)])
            for table in ["thread", "message", "messageLabel", "messagePart", "label", "sendAs", "syncState", "finishedSync"] {
                let columns = try db.columns(in: table).map { "\"\($0.name)\"" }.joined(separator: ", ")
                try db.execute(sql: "INSERT INTO main.\"\(table)\" (\(columns)) SELECT \(columns) FROM synced.\"\(table)\"")
            }
            try db.execute(sql: "DETACH synced")
            // Within 30 days of the app's clock, so that the walks' answers aren't old (decision 0174).
            let asked = Date.now.addingTimeInterval(-2 * 86_400).millisecondsSince1970
            try db.execute(sql: """
                UPDATE message SET dmarcVerdict = NULL WHERE id <> 'm-icon';
                INSERT INTO openedDomain (domain, openedAt, iconAskedAt, iconResult, iconHost) VALUES
                  ('news.tidewell.example', \(asked), \(asked), 'noIcon', NULL),
                  ('post.quillfeather.example', \(asked), \(asked), 'noIcon', NULL),
                  ('news.fernway.example', \(asked), \(asked), 'icon', 'fernway.example');
                INSERT INTO iconHost (host, askedAt, result) VALUES
                  ('news.tidewell.example', \(asked), 'noIcon'), ('tidewell.example', \(asked), 'noIcon'),
                  ('post.quillfeather.example', \(asked), 'noIcon'), ('quillfeather.example', \(asked), 'noIcon'),
                  ('news.fernway.example', \(asked), 'noIcon'), ('fernway.example', \(asked), 'icon');
                """)
        }
        try Schema.migrator.migrate(queue, upTo: Schema.homePages)
        try await queue.write { db in
            let asked = Date.now.addingTimeInterval(-3_600).millisecondsSince1970
            try db.execute(sql: """
                INSERT INTO companyLogo (domain, askedAt, hasLogo) VALUES ('brackenbury.example', \(asked), 0);
                INSERT INTO iconHost (host, askedAt, result) VALUES ('brackenbury.example', \(asked), 'noIcon');
                INSERT INTO homePage (domain, askedAt, result) VALUES ('brackenbury.example', \(asked), 'noIcon');
                INSERT INTO inboxLookup (domain, askedAt, tries) VALUES ('brackenbury.example', \(asked), 3);
                """)
        }
        try queue.close()
        let cache = RemoteImageCache(folder: folder.appending(path: "DomainIcons"), limit: .max)
        try await cache.store(
            TestIcon.png(120, 120), mimeType: "image/png", at: #require(URL(string: "https://fernway.example")),
            generation: cache.generation)
    }

    /// The first sync after the update, with no sign-out and nothing opened. The company kept as having no icon shows the
    /// logo it publishes, and the other the icon its home page names. The icon on the phone shows from the start, and stays.
    /// No path of theirs that has answered is asked again. The company whose lookups were used up is looked up once more, in
    /// full, and shows its icon (decision 0174).
    @Test func aStoreFromBeforeTheUpdateGetsItsPicturesFromASync() async throws {
        try await withFolder { folder in
            try await fillAsBeforeTheUpdate(folder)
            let companies = WatchedCompanies()
            let mail = try launch(in: folder, companies)
            @MainActor func verdictsOwed() throws -> Int? {
                try mail.store.reader.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM message WHERE dmarcVerdict IS NULL") }
            }
            #expect(mail.threads.count == 8)
            #expect(try verdictsOwed() == 7)
            let opened = try openedDomains(in: mail.store)
            #expect(opened == ["news.fernway.example", "news.tidewell.example", "post.quillfeather.example"])
            let inbox = try Shown(InboxView(mail: mail), mail)
            defer { inbox.host.close() }
            try await wait("the icon from before the update") {
                (try? inbox.avatars())?.contains("the icon kept from before") == true
            }
            #expect(companies.names.isEmpty && companies.urls.isEmpty, "Asked before a sync")

            await mail.refresh()
            #expect(mail.lastFailureDiagnostic == nil)
            let rows = Self.rows.map { $0 == "Fernway's icon" ? "the icon kept from before" : $0 }
            try await inbox.waitFor(rows, "updated")
            try await settle()
            #expect(try inbox.avatars() == rows)
            #expect(try verdictsOwed() == 0)
            #expect(try openedDomains(in: mail.store) == opened)
            #expect(companies.names.sorted() == Self.names)
            let answered = ["fernway.example", "quillfeather.example"]
                .flatMap { ["https://\($0)/apple-touch-icon.png", "https://\($0)/favicon.ico"] }
            #expect(companies.urls.sorted() == Self.urls.filter { !answered.contains($0) })
        }
    }
}
