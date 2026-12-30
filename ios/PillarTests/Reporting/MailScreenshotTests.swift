import Bugger
import ComposeFeature
import Foundation
import MailFeature
import Observation
import PillarAvatars
import PillarContacts
import PillarStore
import PillarSync
import PillarUI
import SwiftUI
import Testing
import UIKit
@testable import Pillar

/// What Bugger's screenshot holds over fixture mail: the inbox rows and the thread are black while they are the
/// screen in view, and unmarked while a sheet covers them (`mailIsCovered`), so the sheet is what the shot shows.
/// Each capture is attached as a PNG, which `scripts/test-ios` exports to `ios/build/attachments`.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct MailScreenshotTests {
    @Test func theInboxRowsAreBlackUntilASheetCoversThem() async throws {
        let mail = MailModel(store: try Fixture.store(), syncer: ScriptedSyncer())
        #expect(mail.threads.count == 3)
        let cover = Cover()
        let screen = try Screen(InboxHost(mail: mail, cover: cover))
        defer { screen.close() }

        let shown = try await screen.capture(until: { $0.longestBlackRun > 0.5 })
        Attachment.record(shown.data, named: "inbox-capture.png")
        #expect(shown.longestBlackRun > 0.5, "The inbox rows aren't black")

        cover.isCovered = true
        let covered = try await screen.capture(until: { $0.longestBlackRun < 0.25 })
        Attachment.record(covered.data, named: "inbox-covered-capture.png")
        #expect(covered.longestBlackRun < 0.25, "The rows stay black under a sheet")

        cover.isCovered = false
        let uncovered = try await screen.capture(until: { $0.longestBlackRun > 0.5 })
        #expect(uncovered.longestBlackRun > 0.5, "The rows aren't black again once the sheet goes")
    }

    enum AvatarScreen: CaseIterable { case inbox, search, thread }

    /// The avatars are mail too (decisions 0098, 0106 and 0108): on each screen that has them, initials, a contact's
    /// photo and a company's icon all show while a sheet covers the mail, and none does in the shot. The lists also have a
    /// logo a company publishes (decision 0135) and a JPEG another's home page names (decision 0161), in the icon's colour.
    @Test(arguments: AvatarScreen.allCases)
    func everyAvatarIsBlack(place: AvatarScreen) async throws {
        let store = try Fixture.store()
        let shop = EmailAddress(name: "Shop", address: "news@shop.example.com")
        var news = Fixture.message("m-sale", thread: "t-sale", minutes: 60, from: shop, subject: "Lunch sale")
        var reply = Fixture.message("m-all", thread: "t-lunch", minutes: -10, from: shop, subject: "Lunch on Friday")
        (news.dmarcVerdict, reply.dmarcVerdict) = (.pass, .pass)
        // With the lunch thread's Bruno and the shop's icon, Ada's initials make the third in a search for lunch.
        let menu = Fixture.message("m-menu", thread: "t-menu", minutes: 70, from: Fixture.ada, subject: "Lunch menu")
        var kettle = Fixture.message(
            "m-kettle", thread: "t-kettle", minutes: 80, from: EmailAddress(address: "news@kettles.example"), subject: "Lunch kettle")
        var book = Fixture.message(
            "m-book", thread: "t-book", minutes: 90, from: EmailAddress(address: "news@books.example"), subject: "Lunch reading")
        (kettle.dmarcVerdict, book.dmarcVerdict) = (.pass, .pass)
        try store.apply(SyncBatch(messages: [news, reply, menu, kettle, book]))
        let folder = FileManager.default.temporaryDirectory.appending(path: "ScreenshotIcon-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let logo = TestLogo.file("<rect width='100' height='100' fill='#ff00ff'/>")
        let jpeg = try TestIcon.file(.jpeg, side: 180)
        let sites = RecordingSites { url in
            switch url.absoluteString {
            case "https://example.com/apple-touch-icon.png": .image(TestIcon.png(180, 180))
            case "https://files.example.com/logo.svg": .image(logo)
            case "https://books.example/": .page("<link rel=icon href=/named.jpg>")
            case "https://books.example/named.jpg": .image(jpeg)
            default: .missing
            }
        }
        let mail = MailModel(
            store: store, syncer: ScriptedSyncer(), attachments: FakeAttachmentCache(), sender: FakeMailSender(),
            drafts: .temporary(), contacts: FakeContacts(access: .allowed), domainIcons: DomainIcons(
                store: store, fetcher: DomainIconFetcher(transport: sites), logoRecords: KettlesLogo(), folder: folder,
                isOnline: { true }))
        mail.domainIcons?.opened(
            try store.recordOpenedDomains(messageIDs: ["m-sale", "m-kettle", "m-book"], at: .now) { _ in false })

        let cover = Cover()
        cover.isCovered = true
        let host = place == .thread
            ? AnyView(ThreadHost(thread: mail.thread(for: ThreadRoute(threadID: "t-lunch")), cover: cover))
            : AnyView(InboxHost(mail: mail, cover: cover))
        let screen = try Screen(host
            .environment(\.contactPhotos, mail.contactPhotos).environment(\.domainIcons, mail.domainIcons))
        defer { screen.close() }
        if place == .search {
            mail.search.setEditing(true)
            mail.search.text = "lunch"
        }
        // At least half of a 40-point circle of each, and in the lists more than two whole ones in the icon's colour, so all
        // three companies' pictures.
        func hasAll(_ capture: Capture) -> Bool {
            let circle = 1_257 * pow(Double(capture.width) / screen.window.bounds.width, 2)
            return Double(min(capture.avatarPixels, capture.photoPixels)) > circle / 2
                && Double(capture.iconPixels) > circle * (place == .thread ? 0.5 : 2.2)
        }
        let covered = try await screen.capture(until: {
            hasAll($0) && (place != .search || mail.search.phase == .results)
        })
        Attachment.record(covered.data, named: "\(place)-avatars-unmarked-capture.png")
        #expect(place != .search || mail.search.phase == .results, "The search found nothing")
        #expect(
            hasAll(covered), """
                Not all of them show without the marks, so this can't tell them black: initials \(covered.avatarPixels), \
                photo \(covered.photoPixels), icon \(covered.iconPixels) px
                """)

        cover.isCovered = false
        let shown = try await screen.capture(until: { $0.longestBlackRun > 0.5 })
        Attachment.record(shown.data, named: "\(place)-avatars-capture.png")
        #expect(shown.longestBlackRun > 0.5, "The mail isn't black")
        #expect(
            shown.avatarPixels == 0 && shown.photoPixels == 0 && shown.iconPixels == 0,
            "In the shot: initials \(shown.avatarPixels), photo \(shown.photoPixels), icon \(shown.iconPixels) px")
    }

    private struct KettlesLogo: CompanyLogoRecords {
        func logoURL(for mainDomain: String) async throws -> URL? {
            mainDomain == "kettles.example" ? URL(string: "https://files.example.com/logo.svg") : nil
        }
    }

    /// A real sheet with `onSheetCovering` alone: the marks come off once it is up, and are back as it starts to go.
    @Test func theInboxRowsAreBlackAgainAsARealSheetStartsToGo() async throws {
        let mail = MailModel(store: try Fixture.store(), syncer: ScriptedSyncer()), cover = Cover()
        let screen = try Screen(SheetHost(mail: mail, cover: cover))
        defer { screen.close() }
        #expect(try await screen.capture(until: { $0.longestBlackRun > 0.5 }).longestBlackRun > 0.5, "The inbox rows aren't black")

        cover.showsSheet = true
        #expect(try await screen.capture(until: { $0.longestBlackRun < 0.25 }).longestBlackRun < 0.25, "The sheet is black once up")

        cover.showsSheet = false
        // A tenth of a second into the dismissal, as before decision 0176: the capture is of the sheet on its way.
        let going = try await screen.capture(after: .milliseconds(100), until: { _ in true })
        #expect(screen.window.rootViewController?.presentedViewController != nil, "The sheet had gone before the capture")
        #expect(going.longestBlackRun > 0.5, "The rows aren't black while the sheet goes")
    }

    /// The compose sheet covers the inbox, so the rows under it are unmarked once it is up, and shows mail of its
    /// own: its fields are black in the shot.
    @Test func theComposeSheetCoversTheInboxAndItsFieldsAreBlack() async throws {
        let store = try Fixture.store()
        try store.replaceSendAs([SendAsAddress(address: "sam@example.com", displayName: "Sam Tester", isPrimary: true,
                                               isDefault: true)])
        let mail = MailModel(store: store, syncer: ScriptedSyncer())
        let compose = ComposeOpener(mail: mail).compose(nil)
        compose.to = "ada@example.com"
        compose.subject = "Lunch on Friday"
        compose.body = "Are we still on for Friday?"
        let cover = Cover()
        let screen = try Screen(ComposeHost(mail: mail, compose: compose, cover: cover))
        defer { screen.close() }
        #expect(try await screen.capture(until: { $0.longestBlackRun > 0.5 }).longestBlackRun > 0.5, "The inbox rows aren't black")

        cover.showsSheet = true
        _ = try await screen.capture(until: { _ in cover.isCovered })
        #expect(cover.isCovered, "The compose sheet doesn't set mailIsCovered once it is up")
        let fields = try await screen.capture(until: { $0.longestBlackRun > 0.5 && $0.blackRows > 0.05 })
        Attachment.record(fields.data, named: "compose-capture.png")
        #expect(fields.longestBlackRun > 0.5, "The compose fields aren't black")
        #expect(fields.blackRows > 0.05, "Too little of the compose sheet is black")
    }

    /// Compose's recipient suggestions are people from stored mail: each row is black in the shot.
    @Test func theRecipientSuggestionsAreBlack() async throws {
        let people = [
            RecipientSuggestion(name: "Maya Chen", address: "maya@example.com"),
            RecipientSuggestion(name: "May Patel", address: "may@example.com"),
        ]
        let screen = try Screen(VStack {
            RecipientSuggestionList(suggestions: people) { _ in }
            Spacer()
        })
        defer { screen.close() }

        let shown = try await screen.capture(until: { $0.longestBlackRun > 0.5 && $0.blackRows > 0.1 })
        Attachment.record(shown.data, named: "suggestions-capture.png")
        #expect(shown.longestBlackRun > 0.5, "The suggestion rows aren't black")
        #expect(shown.blackRows > 0.1, "Too little of the list is black")
    }

    /// So are their avatars (decision 0136): a photo, a held icon and initials show only with the marks off.
    @Test func theRecipientSuggestionsAvatarsAreBlack() async throws {
        let store = try Fixture.store()
        let folder = FileManager.default.temporaryDirectory.appending(path: "ScreenshotRecipient-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        var sale = Fixture.message(
            "m-sale", thread: "t-sale", minutes: 60, from: EmailAddress(address: "news@fernway.example"), subject: "Sale")
        sale.dmarcVerdict = .pass
        try store.apply(SyncBatch(messages: [sale]))
        let sites = RecordingSites { _ in .image(TestIcon.png(180, 180)) }
        let icons = DomainIcons(
            store: store, fetcher: DomainIconFetcher(transport: sites), folder: folder, isOnline: { true })
        icons.opened(try store.recordOpenedDomains(messageIDs: ["m-sale"], at: .now) { _ in false })
        let photos = ContactPhotos(contacts: FakeContacts(access: .allowed))
        let people = [Fixture.ada, Fixture.bruno, EmailAddress(name: "Bea Thornton", address: "bea@fernway.example")]
            .map { RecipientSuggestion(name: $0.name, address: $0.address) }
        let cover = Cover()
        cover.isCovered = true
        let screen = try Screen(SuggestionsHost(people: people, cover: cover)
            .environment(\.contactPhotos, photos).environment(\.domainIcons, icons))
        defer { screen.close() }
        // Each at least half of one 40-point circle, at one pixel a point.
        let covered = try await screen.capture(until: {
            $0.avatarPixels > 600 && $0.photoPixels > 600 && $0.iconPixels > 600
        })
        #expect(
            covered.avatarPixels > 600 && covered.photoPixels > 600 && covered.iconPixels > 600,
            "Not all three show without the marks, so this can't tell them black")

        cover.isCovered = false
        let shown = try await screen.capture(until: { $0.longestBlackRun > 0.5 })
        Attachment.record(shown.data, named: "suggestions-avatars-capture.png")
        #expect(shown.longestBlackRun > 0.5, "The suggestion rows aren't black")
        #expect(
            shown.avatarPixels == 0 && shown.photoPixels == 0 && shown.iconPixels == 0,
            "In the shot: initials \(shown.avatarPixels), photo \(shown.photoPixels), icon \(shown.iconPixels) px")
    }

    /// So are the chips of a recipient field, with the avatar each has: a photo, a held icon and initials show only with
    /// the marks off.
    @Test func theRecipientChipsAndTheirAvatarsAreBlack() async throws {
        let store = try Fixture.store()
        let folder = FileManager.default.temporaryDirectory.appending(path: "ScreenshotChips-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        var sale = Fixture.message(
            "m-sale", thread: "t-sale", minutes: 60, from: EmailAddress(address: "news@fernway.example"), subject: "Sale")
        sale.dmarcVerdict = .pass
        try store.apply(SyncBatch(messages: [sale]))
        let sites = RecordingSites { _ in .image(TestIcon.png(180, 180)) }
        let icons = DomainIcons(
            store: store, fetcher: DomainIconFetcher(transport: sites), folder: folder, isOnline: { true })
        icons.opened(try store.recordOpenedDomains(messageIDs: ["m-sale"], at: .now) { _ in false })
        let photos = ContactPhotos(contacts: FakeContacts(access: .allowed))
        let model = ComposeOpener.newMail(on: store)
        model.to = "ada@example.com, bruno@example.com, bea@fernway.example, "
        let cover = Cover()
        cover.isCovered = true
        let screen = try Screen(ChipsHost(model: model, cover: cover)
            .environment(\.contactPhotos, photos).environment(\.domainIcons, icons))
        defer { screen.close() }
        // Each at least half of one circle as tall as a line of text, at one pixel a point.
        func hasAll(_ capture: Capture) -> Bool {
            capture.avatarPixels > 150 && capture.photoPixels > 150 && capture.iconPixels > 150
        }
        let covered = try await screen.capture(until: hasAll)
        #expect(hasAll(covered), "Not all three show without the marks, so this can't tell them black")

        cover.isCovered = false
        // A chip is much narrower than the screen, and its text has no run of black near this long.
        let shown = try await screen.capture(until: { $0.longestBlackRun > 0.2 })
        Attachment.record(shown.data, named: "chips-avatars-capture.png")
        #expect(shown.longestBlackRun > 0.2, "The chips aren't black")
        #expect(
            shown.avatarPixels == 0 && shown.photoPixels == 0 && shown.iconPixels == 0,
            "In the shot: initials \(shown.avatarPixels), photo \(shown.photoPixels), icon \(shown.iconPixels) px")
    }

    @Test func theThreadIsBlack() async throws {
        // Both multiline messages fit above the fold and give the coverage check enough rows to count.
        let store = try Fixture.store(
            lunch: """
                Are we still on for Friday?
                I booked a table for two.
                See you there at noon.
                """,
            lunchReply: """
                Count me in.
                I'll meet you outside the cafe.
                Thanks for booking the table.
                """)
        let thread = openThread("t-lunch", in: store)
        #expect(thread.messages.count == 2)
        let screen = try Screen(NavigationStack { ThreadView(model: thread) }.preferredColorScheme(.light))
        defer { screen.close() }

        let shown = try await screen.capture {
            $0.blackRows > 0.3 && $0.blackBands(widerThan: 0.8) == 2 && $0.blackBands(widerThan: 0.3) == 3
        }
        Attachment.record(shown.data, named: "thread-capture.png")
        #expect(shown.longestBlackRun > 0.5, "The thread isn't black")
        #expect(shown.blackRows > 0.3, "The message masks cover at most 30% of the screenshot rows")
        #expect(shown.blackBands(widerThan: 0.8) == 2, "The two messages should each have a wide black mask")
        #expect(shown.blackBands(widerThan: 0.3) == 3, "The subject should have its own narrower black mask")
    }

    /// The search mask follows the same covering-sheet rule as the individual mail marks.
    @Test func theSearchMaskFollowsTheSessionAndCoveringSheet() async throws {
        let mail = MailModel(store: try Fixture.store(), syncer: ScriptedSyncer())
        let cover = Cover()
        let screen = try Screen(InboxHost(mail: mail, cover: cover))
        defer { screen.close() }

        mail.search.setEditing(true)
        mail.search.text = "lunch"
        let results = try await screen.capture(until: { $0.blackRows > 0.8 && mail.search.phase == .results })
        #expect(mail.search.phase == .results)
        #expect(results.blackRows > 0.8, "The search mask is missing while the session is active")

        cover.isCovered = true
        let covered = try await screen.capture(until: { $0.longestBlackRun < 0.25 })
        #expect(covered.longestBlackRun < 0.25, "The search mark stays under a covering sheet")

        cover.isCovered = false
        mail.search.end()
        let inbox = try await screen.capture(until: { $0.longestBlackRun > 0.5 && $0.blackRows < 0.5 })
        #expect(inbox.longestBlackRun > 0.5, "The inbox is missing its mail redaction")
        #expect(inbox.blackRows < 0.5, "The search mark stays after the session ends")
    }

    /// An HTML mail's web view is black like any mail view, and shows once a sheet covers it.
    @Test func theHTMLMailIsBlackUntilASheetCoversIt() async throws {
        let thread = openThread("t-news", in: try Fixture.store())
        #expect(thread.messages.count == 1)
        let cover = Cover()
        let screen = try Screen(ThreadHost(thread: thread, cover: cover))
        defer { screen.close() }

        // The web view grows to the mail's height once it has loaded.
        let shown = try await screen.capture(until: { $0.longestBlackRun > 0.5 && $0.blackRows > 0.3 })
        Attachment.record(shown.data, named: "html-thread-capture.png")
        #expect(shown.longestBlackRun > 0.5, "The HTML thread isn't black")
        #expect(shown.blackRows > 0.3, "Less than a third of the HTML thread's screen is black")

        cover.isCovered = true
        let covered = try await screen.capture(until: { $0.longestBlackRun < 0.25 })
        Attachment.record(covered.data, named: "html-thread-covered-capture.png")
        #expect(covered.longestBlackRun < 0.25, "The HTML thread stays black under a sheet")
    }

    /// FR-27: an attachment's Quick Look preview is mail, so the shot is black over it while it is up, with the
    /// thread under it unmarked (`mailIsCovered`) so its marks don't stand in; once it goes, the thread is black.
    @Test func anAttachmentsPreviewIsBlackWhileItCoversTheThread() async throws {
        let cache = FakeAttachmentCache(bytes: ["m3": ["1": FakeGmailServer.logo]])
        let thread = openThread("t-garden", in: try Fixture.store(), attachments: cache)
        let item = try #require(thread.messages.first)
        let row = try #require(AttachmentRow.rows(messageID: item.id, parts: item.bodyParts).first)
        let screen = try Screen(NavigationStack { ThreadView(model: thread) })
        defer { screen.close() }
        let shown = try await screen.capture(until: { $0.longestBlackRun > 0.5 })
        #expect(shown.longestBlackRun > 0.5, "The thread isn't black")
        #expect(shown.blackRows < 0.5, "The thread alone is black over half the screen, so can't tell the preview")

        await thread.opener.open(row)
        #expect(thread.opener.preview != nil)
        let covered = try await screen.capture(until: { $0.blackRows > 0.75 })
        Attachment.record(covered.data, named: "attachment-preview-capture.png")
        #expect(screen.window.rootViewController?.presentedViewController != nil, "The preview isn't up")
        #expect(covered.blackRows > 0.75, "The preview isn't black: \(covered.blackRows) of its rows are")

        thread.opener.preview = nil
        let uncovered = try await screen.capture(until: { $0.longestBlackRun > 0.5 })
        #expect(uncovered.longestBlackRun > 0.5, "The thread isn't black again once the preview goes")
    }
}

private struct SuggestionsHost: View {
    let people: [RecipientSuggestion]
    let cover: Cover

    var body: some View {
        VStack {
            RecipientSuggestionList(suggestions: people) { _ in }
            Spacer()
        }
        .environment(\.mailIsCovered, cover.isCovered)
    }
}

private struct ChipsHost: View {
    let model: ComposeModel
    let cover: Cover

    var body: some View {
        VStack {
            RecipientChipField(model: model, field: .to, name: "To") { _ in } entry: { EmptyView() }
            Spacer()
        }
        .environment(\.mailIsCovered, cover.isCovered)
    }
}

private struct ThreadHost: View {
    let thread: ThreadModel
    let cover: Cover

    var body: some View {
        NavigationStack { ThreadView(model: thread) }
            .environment(\.mailIsCovered, cover.isCovered)
    }
}

@MainActor
@Observable
private final class Cover {
    var isCovered = false
    var showsSheet = false
}

/// Settings' wiring in `MainView`, without its `onChange` fallback, so only the sheet's own reader is tested.
private struct SheetHost: View {
    let mail: MailModel
    @Bindable var cover: Cover

    var body: some View {
        NavigationStack { InboxView(mail: mail) }
            .environment(\.mailIsCovered, cover.isCovered)
            .sheet(isPresented: $cover.showsSheet) { Text("Sheet").onSheetCovering { cover.isCovered = $0 } }
    }
}

/// `MainView`'s compose wiring: the inbox under a compose sheet that reports when it covers it.
private struct ComposeHost: View {
    let mail: MailModel
    let compose: ComposeModel
    @Bindable var cover: Cover

    var body: some View {
        NavigationStack { InboxView(mail: mail) }
            .environment(\.mailIsCovered, cover.isCovered)
            .sheet(isPresented: $cover.showsSheet) {
                ComposeView(model: compose) {}.onSheetCovering { cover.isCovered = $0 }
            }
    }
}

private struct InboxHost: View {
    let mail: MailModel
    let cover: Cover

    var body: some View {
        NavigationStack { InboxView(mail: mail) }
            .environment(\.mailIsCovered, cover.isCovered)
            .environment(\.domainIcons, mail.domainIcons)
    }
}

/// A window of its own in the test host's scene, captured the way Bugger captures a report's screenshot.
@MainActor
private final class Screen {
    let scene: UIWindowScene
    let window: UIWindow

    init(_ view: some View) throws {
        scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: view.installsMailRedaction())
        window.isHidden = false
    }

    func close() {
        window.isHidden = true
        window.rootViewController = nil
    }

    /// Captures, `after` each layout, until `accept` takes the capture, or 10 seconds pass; returns the last capture.
    func capture(after pause: Duration = .milliseconds(20), until accept: (Capture) -> Bool) async throws -> Capture {
        var last: Capture?
        let deadline = ContinuousClock.now + .seconds(10)
        while last == nil || ContinuousClock.now < deadline {
            window.layoutIfNeeded()
            try await Task.sleep(for: pause)
            let window = self.window
            let attachment = BuggerScreenCapture.capture(scene: scene, includingWindow: { $0 === window })
            let capture = try Capture(data: try #require(attachment?.data))
            last = capture
            if accept(capture) { break }
        }
        return try #require(last)
    }
}

/// A capture, measured by its solid black: what Bugger paints over a marked view. Text is never this wide.
private struct Capture {
    private let blackRunByRow: [Double]
    let data: Data
    /// In pixels.
    let width: Int
    /// The longest run of black pixels along one row, as a share of the width.
    let longestBlackRun: Double
    /// The share of rows that are at least half black.
    let blackRows: Double
    /// The pixels in the colour of the avatar of a sender in `Fixture`.
    let avatarPixels: Int
    /// The pixels in the sky of the fake Contacts' photo of Bruno.
    let photoPixels: Int
    /// The pixels in the colour of `TestIcon`.
    let iconPixels: Int

    /// Counts the solid masks separated by the thread's dividers. A band must span at least 2% of the
    /// image's height so a dark line isn't mistaken for a mail mask.
    func blackBands(widerThan width: Double) -> Int {
        let minimumHeight = Double(blackRunByRow.count) * 0.02
        var bands = 0
        var bandHeight = 0
        for run in blackRunByRow + [0] {
            if run > width {
                bandHeight += 1
            } else {
                if Double(bandHeight) >= minimumHeight { bands += 1 }
                bandHeight = 0
            }
        }
        return bands
    }

    @MainActor
    init(data: Data) throws {
        self.data = data
        let image = try #require(UIImage(data: data)?.cgImage)
        let width = image.width, height = image.height
        self.width = width
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let context = try #require(CGContext(
            data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

        var rowWidths: [Double] = []
        let avatars = [Fixture.ada, Fixture.bruno].map { sender in
            let color = DrawnInitials(sender: sender).color.resolve(in: EnvironmentValues())
            return [color.red, color.green, color.blue].map { Int(($0 * 255).rounded()) }
        }
        var longest = 0, halfBlackRows = 0, avatarPixels = 0, photoPixels = 0, iconPixels = 0
        for y in 0..<height {
            var run = 0, rowLongest = 0
            for x in 0..<width {
                let i = (y * width + x) * 4
                if avatars.contains(where: { color in (0..<3).allSatisfy { abs(Int(pixels[i + $0]) - color[$0]) <= 3 } }) {
                    avatarPixels += 1
                }
                if pixels[i] < 40, abs(Int(pixels[i + 1]) - 200) < 20, abs(Int(pixels[i + 2]) - 230) < 20 { photoPixels += 1 }
                if pixels[i] > 240, pixels[i + 1] < 60, pixels[i + 2] > 240 { iconPixels += 1 }
                if pixels[i] < 8, pixels[i + 1] < 8, pixels[i + 2] < 8 {
                    run += 1
                    rowLongest = max(rowLongest, run)
                } else {
                    run = 0
                }
            }
            longest = max(longest, rowLongest)
            rowWidths.append(Double(rowLongest) / Double(width))
            if rowLongest * 2 >= width { halfBlackRows += 1 }
        }
        blackRunByRow = rowWidths
        longestBlackRun = Double(longest) / Double(width)
        blackRows = Double(halfBlackRows) / Double(height)
        self.avatarPixels = avatarPixels
        self.photoPixels = photoPixels
        self.iconPixels = iconPixels
    }
}

/// Made-up people on example.com: a thread with a reply, a single-message thread and an HTML mail, all with bodies.
private enum Fixture {
    static let ada = EmailAddress(name: "Ada Fernsby", address: "ada@example.com")
    static let bruno = EmailAddress(name: "Bruno Quill", address: "bruno@example.com")
    static let me = EmailAddress(name: "Sam Tester", address: "sam@example.com")

    static func message(_ id: String, thread: String, minutes: Double, from: EmailAddress, subject: String) -> Message {
        Message(id: id, threadID: thread, internalDate: Date(timeIntervalSince1970: 1_797_000_000 + minutes * 60),
                labelIDs: [Label.inboxID], snippet: "Snippet of \(id)",
                headers: MessageHeaders(subject: subject, from: from, to: [me]))
    }

    /// A mail long enough to fill the screen, on a white page, as HTML mail mostly is.
    static let newsletter = "<h2>This week on Hollow Lane</h2>"
        + (1...30).map { "<p>Item \($0): the street fair is on Saturday from ten until four.</p>" }.joined()

    /// An image attachment of m3, sent inside the message.
    static let voucher = MessagePart(
        partID: "1", mimeType: "image/png", filename: "voucher.png", size: FakeGmailServer.logo.count,
        inlineData: FakeGmailServer.logo)

    static func store(lunch: String = "Are we still on for Friday?", lunchReply: String = "Count me in.") throws -> MailStore {
        let store = try MailStore.inMemory()
        let plain = { (text: String) in [MessagePart(partID: "0", mimeType: "text/plain", text: text, size: text.utf8.count)] }
        try store.apply(SyncBatch(
            messages: [
                message("m1", thread: "t-lunch", minutes: 0, from: ada, subject: "Lunch on Friday"),
                message("m2", thread: "t-lunch", minutes: 30, from: bruno, subject: "Re: Lunch on Friday"),
                message("m3", thread: "t-garden", minutes: 10, from: ada, subject: "Garden club minutes"),
                message("m4", thread: "t-news", minutes: 20, from: bruno, subject: "This week on Hollow Lane"),
            ],
            bodyParts: ["m1": plain(lunch), "m2": plain(lunchReply),
                        "m3": plain("Bulbs arrive soon.") + [voucher], "m4": [MessagePart(partID: "1", mimeType: "text/html",
                            text: Self.newsletter, size: newsletter.utf8.count)]],
            historyID: "100"))
        return store
    }
}
