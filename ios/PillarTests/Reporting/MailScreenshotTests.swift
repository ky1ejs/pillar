import Bugger
import ComposeFeature
import Foundation
import MailFeature
import Observation
import PhotosUI
import PillarAuth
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
        // Only the strip above the sheet still has wide runs of black.
        #expect(try await screen.capture(until: { $0.blackRows < 0.15 }).blackRows < 0.15, "The sheet is black once up")

        cover.showsSheet = false
        // A tenth of a second into the dismissal, as before decision 0176: the capture is of the sheet on its way.
        let going = try await screen.capture(after: .milliseconds(100), until: { _ in true })
        #expect(screen.window.rootViewController?.presentedViewController != nil, "The sheet had gone before the capture")
        #expect(going.longestBlackRun > 0.5, "The rows aren't black while the sheet goes")
        // The window is all black while a sheet moves (decision 0194), so the shot can't tell whether the marks are back.
        #expect(!cover.isCovered, "The rows' own marks aren't back while the sheet goes")
    }

    /// The rows under the compose sheet are unmarked once it is up, and it shows mail of its own: its fields are black in
    /// the shot. Measured inside the sheet, since what shows around it is black whatever its fields are (decision 0194).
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
        // Clear of the black past the corners, which is narrower than a field where it reaches in here.
        let inside = try await screen.sheetAtRest().insetBy(dx: 24, dy: 4)
        #expect(cover.isCovered, "The compose sheet doesn't set mailIsCovered once it is up")
        let fields = try await screen.shot { $0.blackBands(in: inside, widerThan: 80) == 4 }
        Attachment.record(fields.data, named: "compose-capture.png")
        let bands = fields.blackBands(in: inside, widerThan: 80)
        #expect(bands == 4, "From, To, the subject and the message should each be black, and \(bands) of them are")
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
    /// Measured at rest and inside the sheet, since the black around it doesn't come from the preview's own mark.
    @Test func anAttachmentsPreviewIsBlackWhileItCoversTheThread() async throws {
        let cache = FakeAttachmentCache(bytes: ["m3": ["1": FakeGmailServer.logo]])
        let thread = openThread("t-garden", in: try Fixture.store(), attachments: cache)
        let item = try #require(thread.messages.first)
        let row = try #require(AttachmentRow.rows(messageID: item.id, parts: item.bodyParts).first)
        let screen = try Screen(NavigationStack { ThreadView(model: thread) })
        defer { screen.close() }
        let shown = try await screen.capture(until: { $0.longestBlackRun > 0.5 })
        #expect(shown.longestBlackRun > 0.5, "The thread isn't black")

        await thread.opener.open(row)
        #expect(thread.opener.preview != nil)
        let inside = try await screen.sheetAtRest().intersection(screen.window.bounds).insetBy(dx: 24, dy: 24)
        let covered = try await screen.shot { $0.share(of: .black, in: inside) > 0.999 }
        Attachment.record(covered.data, named: "attachment-preview-capture.png")
        #expect(screen.window.rootViewController?.presentedViewController != nil, "The preview isn't up")
        let share = covered.share(of: .black, in: inside)
        #expect(share > 0.999, "The preview isn't black: \(share) of it is")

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

/// Mail in a colour nothing else on the screen has (`TestIcon.color`), so any of it left in the shot is a leak
/// (PILLAR-378).
extension MailScreenshotTests {
    /// An attachment whose page is all one colour, and larger than the sheet it is shown in.
    enum FullPage: CaseIterable {
        case photo, pdf, html

        var part: MessagePart {
            let (name, type) = switch self {
            case .photo: ("page.png", "image/png")
            case .pdf: ("page.pdf", "application/pdf")
            case .html: ("page.html", "text/html")
            }
            return MessagePart(partID: "1", mimeType: type, filename: name, attachmentID: "a1", size: bytes.count)
        }

        var bytes: Data {
            // The shape of an iPhone's screen, so the page reaches the sheet's edges.
            let page = CGRect(x: 0, y: 0, width: 402, height: 874)
            return switch self {
            case .photo: TestIcon.png(804, 1_748)
            case .pdf: UIGraphicsPDFRenderer(bounds: page).pdfData { pdf in
                for _ in 0..<3 {
                    pdf.beginPage()
                    UIColor(TestIcon.color).setFill()
                    pdf.fill(page)
                }
            }
            case .html: Data(Fixture.fullPage.utf8)
            }
        }
    }

    /// A screen of mail that slides away.
    enum LeavingScreen: Equatable, CustomStringConvertible {
        case preview(FullPage), thread, compose

        var description: String {
            switch self {
            case .preview(let page): "\(page)-preview"
            case .thread: "thread"
            case .compose: "compose"
            }
        }
    }

    /// Everything the attachment can draw is black, to the sheet's edges, the strip at the home indicator included. So is
    /// what shows around the sheet, which leaves only the rim between the two.
    @Test(arguments: FullPage.allCases)
    func aPreviewIsBlackToTheSheetsEdgesAndSoIsAllAroundIt(page: FullPage) async throws {
        let marks = Marks()
        let leaving = try Leaving(.preview(page))
        let screen = try Screen(leaving.host(marks))
        defer { screen.close() }
        try await leaving.show()

        // Settled, too: a sheet still sliding in is black below where it will rest.
        let sheet = { screen.window.rootViewController?.presentedViewController }
        let seen = try await screen.shot { $0.share(of: .page) > 0.2 && sheet()?.isBeingPresented == false }
        #expect(seen.share(of: .page) > 0.2, "The page doesn't show without the marks, so this can't tell it black")

        marks.areInstalled = true
        let view = try #require(sheet()?.view)
        let frame = view.convert(view.bounds, to: screen.window).intersection(screen.window.bounds)
        let shot = try await screen.shot { $0.share(of: .black, in: frame) > 0.999 }
        Attachment.record(shot.data, named: "\(page)-preview-capture.png")
        #expect(shot.count(of: .page) == 0, "The page shows in the shot")
        #expect(shot.share(of: .black, in: frame) > 0.999, "Not all of the sheet is black, at \(frame)")
        #expect(shot.share(of: .black) > 0.999, "Not all around the sheet is black")
    }

    /// A screen of mail sliding away is black until it has gone. Bugger's own mark went at once to where the animation
    /// ends, off the screen, and left the mail showing (`BuggerMark`).
    @Test(arguments: [LeavingScreen.preview(.html), .thread, .compose])
    func mailStaysBlackAsItsScreenSlidesAway(kind: LeavingScreen) async throws {
        // First without the marks, to know that the shots do catch the mail on its way. Not for a thread: UIKit pops it at
        // its own speed, not the window's below, so a slow simulator can miss it.
        for areInstalled in kind == .thread ? [true] : [false, true] {
            let marks = Marks()
            let leaving = try Leaving(kind)
            let screen = try Screen(leaving.host(marks))
            defer { screen.close() }
            try await leaving.show()
            let seen = try await screen.shot { $0.count(of: .page) > 1_000 && !screen.isMoving }
            #expect(seen.count(of: .page) > 1_000, "The mail doesn't show without the marks")
            marks.areInstalled = areInstalled
            let still = try await screen.shot { ($0.count(of: .page) == 0) == areInstalled }
            #expect((still.count(of: .page) == 0) == areInstalled)

            // A twentieth of a sheet's speed, so the shots are of it on its way however slow the simulator is.
            screen.window.layer.speed = 0.05
            leaving.leave()
            try await screen.startsToMove()
            var shown: [Int] = []
            for _ in 0..<3 {
                let shot = try await screen.shot { _ in true }
                Attachment.record(shot.data, named: "\(kind)-leaving-\(areInstalled ? "marked" : "unmarked")-capture.png")
                shown.append(shot.count(of: .page))
            }
            if areInstalled {
                #expect(shown.allSatisfy { $0 == 0 }, "The mail shows while its screen slides away: \(shown) px")
            } else {
                #expect(shown.contains { $0 > 1_000 }, "The mail had gone before the shots, so they can't tell it black")
            }

            // Then it goes, and its black with it.
            screen.window.layer.speed = 1
            let gone = try await screen.shot { _ in !screen.isMoving }
            #expect(gone.share(of: .black) < 0.8, "The black stays once the mail has gone")
        }
    }

    /// While a view moves, the black covers its whole way, from the window's edge behind it to where it is going, and
    /// nothing beside that. Once the view stops, the black is the view's own size.
    @Test func aMovingViewsBlackCoversItsWayAndThenOnlyTheView() async throws {
        let screen = try Screen(Color.white)
        defer { screen.close() }
        let mail = UIHostingController(rootView: TestIcon.color.redactedMail().ignoresSafeArea().installsMailRedaction())
        let start = CGRect(x: 20, y: 100, width: 80, height: 60), end = start.offsetBy(dx: 0, dy: 300)
        mail.view.frame = start
        screen.window.addSubview(mail.view)
        let still = try await screen.shot { $0.share(of: .black, in: start) > 0.999 }
        #expect(still.share(of: .black, in: start) > 0.999)
        #expect(still.count(of: .black) == still.count(of: .black, in: start), "Black outside a view that is still")

        // 20 seconds of it, so the shot is of the view on its way however slow the simulator is.
        screen.window.layer.speed = 0.05
        UIView.animate(withDuration: 1, delay: 0, options: .curveLinear) { mail.view.frame = end }
        let way = CGRect(x: start.minX, y: 0, width: start.width, height: end.maxY)
        let moving = try await screen.shot { $0.share(of: .black, in: way) > 0.999 }
        Attachment.record(moving.data, named: "moving-view-capture.png")
        #expect(mail.view.layer.presentation()?.frame != end, "The view had arrived before the shot")
        #expect(moving.share(of: .black, in: way) > 0.999, "Not all of the view's way is black")
        #expect(moving.count(of: .black) == moving.count(of: .black, in: way), "Black beside the view's way")

        screen.window.layer.speed = 1
        let arrived = try await screen.shot { $0.count(of: .black) == $0.count(of: .black, in: end) }
        #expect(arrived.share(of: .black, in: end) > 0.999)
        #expect(arrived.count(of: .black) == arrived.count(of: .black, in: end), "Black outside the view once it stops")
    }

    /// With Reduce Motion a screen can fade out in place of sliding, and UIKit calls it clear from the start.
    @Test func aFadingViewIsBlackUntilItHasGone() async throws {
        let screen = try Screen(Color.white)
        defer { screen.close() }
        let mail = UIHostingController(rootView: TestIcon.color.redactedMail().ignoresSafeArea().installsMailRedaction())
        let place = CGRect(x: 20, y: 100, width: 80, height: 60)
        mail.view.frame = place
        screen.window.addSubview(mail.view)
        let still = try await screen.shot { $0.share(of: .black, in: place) > 0.999 }
        #expect(still.share(of: .black, in: place) > 0.999)

        screen.window.layer.speed = 0.05
        UIView.animate(withDuration: 1, delay: 0, options: .curveLinear) { mail.view.alpha = 0 }
        let fading = try await screen.shot { _ in true }
        #expect((mail.view.layer.presentation()?.opacity ?? 0) > 0, "The view had gone before the shot")
        #expect(fading.share(of: .black, in: place) > 0.999, "The view shows while it fades")

        screen.window.layer.speed = 1
        let gone = try await screen.shot { $0.count(of: .black) == 0 }
        #expect(gone.count(of: .black) == 0, "The black stays once the view has gone")
    }
}

/// Mail around a sheet (PILLAR-403): a sheet hides only the mail behind it. Above it on an iPhone, beside it on an open
/// iPhone Duo and past its rounded corners the mail still shows, dimmed.
extension MailScreenshotTests {
    /// The sheets the app puts over mail.
    enum AppSheet: CaseIterable { case settings, compose, snoozePicker, attachmentPreview }

    /// No pixel that the mail can draw is in the shot, at rest and as the sheet slides in and out, and the sheet is as it
    /// was without the black.
    @Test(arguments: AppSheet.allCases)
    func theMailAroundASheetIsBlackAndTheSheetIsNot(kind: AppSheet) async throws {
        let marks = Marks(), paper = Paper()
        let file = FileManager.default.temporaryDirectory.appending(path: "Sheet-\(UUID().uuidString).txt")
        try Data("Lunch".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let mail = MailModel(store: try Fixture.store(), syncer: ScriptedSyncer())
        let screen = try Screen(PaperHost(paper: paper) { Self.sheet(kind, over: mail, file: file) }
            .preferredColorScheme(.light)
            .transformEnvironment(\.mailRedactor) { if !marks.areInstalled { $0 = nil } })
        defer { screen.close() }

        paper.showsSheet = true
        let sheet = try await screen.sheetAtRest()
        // Compose's cursor blinks, which would count as a change below.
        screen.window.endEditing(true)
        let seen = try await screen.shot { $0.count(of: .page) > 1_000 }
        Attachment.record(seen.data, named: "\(kind)-over-mail-unmarked-capture.png")
        #expect(seen.count(of: .page) > 1_000, "No mail shows around the sheet, so this can't tell it black")

        marks.areInstalled = true
        // The sheet's own mail, too, is black from here on: compose's fields and the attachment.
        let shot = try await screen.shot { $0.count(of: .page) == 0 }
        Attachment.record(shot.data, named: "\(kind)-over-mail-capture.png")
        #expect(shot.count(of: .page) == 0, "\(shot.count(of: .page)) px of the mail in the shot")
        if kind == .settings || kind == .snoozePicker {
            // Most of this is what shows past the corners. Away from the corners and the rim, nothing is.
            let painted = shot.share(of: .black, in: sheet) - seen.share(of: .black, in: sheet)
            #expect(painted < 0.02, "\(painted) of the sheet is painted black")
            let inside = sheet.insetBy(dx: 24, dy: 24)
            #expect(shot.count(of: .black, in: inside) == seen.count(of: .black, in: inside), "Black inside the sheet")
        }
        // The faintest trace of the mail, such as in a shadow or at an edge, changes with its colour.
        paper.isGreen = true
        // Nothing should change, so there is nothing to wait for but time.
        try await Task.sleep(for: .milliseconds(500))
        let traces = shot.differences(from: try await screen.shot { _ in true })
        #expect(traces.isEmpty, "\(traces.count) px follow the mail's colour, the first at \(traces.prefix(8))")
        paper.isGreen = false

        for shows in [false, true] {
            // A twentieth of a sheet's speed, so the shots are of it on its way however slow the simulator is.
            screen.window.layer.speed = 0.05
            paper.showsSheet = shows
            try await screen.startsToMove()
            for _ in 0..<3 {
                let moving = try await screen.shot { _ in true }.count(of: .page)
                #expect(moving == 0, "\(moving) px of the mail as the sheet slides \(shows ? "in" : "out")")
            }
            #expect(screen.isMoving, "The sheet had stopped before the shots")
            screen.window.layer.speed = 1
            try await screen.comesToRest()
        }
    }

    @ViewBuilder
    private static func sheet(_ kind: AppSheet, over mail: MailModel, file: URL) -> some View {
        switch kind {
        case .settings:
            SettingsView(auth: AuthModel(
                setup: .notConfigured(.missing(setting: AppConfig.Setting.clientID)), secrets: InMemorySecretStore(),
                onSignOut: {}))
        case .compose: ComposeView(model: ComposeOpener(mail: mail).compose(nil)) {}
        case .snoozePicker: SnoozeTimePicker(returnAt: nil) { _ in }
        case .attachmentPreview: QuickLookPreview(url: file) {}.redactedMail().ignoresSafeArea()
        }
    }

    /// A finger can move a sheet that refuses to be dismissed, such as compose with a draft, and UIKit tells it nothing.
    /// The shot can hold an older frame than the sheet's place, so the whole window is black until the finger lets go.
    @Test func theWindowIsBlackWhileAFingerHoldsTheSheet() async throws {
        let paper = Paper()
        let screen = try Screen(PaperHost(paper: paper) { Color.white })
        defer { screen.close() }
        paper.showsSheet = true
        let sheet = try await screen.sheetAtRest()
        let still = try await screen.shot { $0.share(of: .black, in: sheet) < 0.02 }
        #expect(still.share(of: .black, in: sheet) < 0.02, "The sheet is black at rest")

        // By the sheet itself, and by what is in it, as a list at its top does.
        let presented = try #require(screen.window.rootViewController?.presentedViewController)
        let panel = try #require(presented.presentationController?.presentedView)
        #expect(panel.gestureRecognizers?.contains { $0 is UIPanGestureRecognizer } == true, "The sheet's own drag isn't here")
        for view in [panel, try #require(presented.view)] {
            let finger = Finger()
            view.addGestureRecognizer(finger)
            #expect(try await screen.shot { _ in true }.share(of: .black) == 1, "The mail isn't black under a finger")

            finger.isDown = false
            #expect(try await screen.shot { _ in true }.share(of: .black, in: sheet) < 0.02, "The black stays after the finger")
        }
    }

    private final class Finger: UIPanGestureRecognizer {
        var isDown = true
        override var state: UIGestureRecognizer.State {
            get { isDown ? .changed : .possible }
            set {}
        }
    }

    /// What the system can put over one of the app's sheets.
    enum OverSheet: CaseIterable { case dialog, alert, popover, menu, sheet, photoPicker }

    /// Anything over the sheet but another sheet of the app's can spread the mail's colour through its glass, or move the
    /// sheet under it and say nothing of it (the photo picker, on an open iPhone Duo). So the whole window is black from
    /// when it comes until it has gone.
    @Test(arguments: OverSheet.allCases)
    func theWindowIsBlackWhileSomethingElseIsOverTheSheet(kind: OverSheet) async throws {
        let paper = Paper(), over = Paper()
        let screen = try Screen(PaperHost(paper: paper) { OverHost(kind: kind, over: over) })
        defer { screen.close() }
        paper.showsSheet = true
        let sheet = try await screen.sheetAtRest()
        let before = try await screen.shot { $0.share(of: .black, in: sheet) < 0.02 }
        #expect(before.share(of: .black, in: sheet) < 0.02, "The sheet is black at rest")

        let presented = try #require(screen.window.rootViewController?.presentedViewController)
        over.showsSheet = true
        _ = try await screen.shot { _ in presented.presentedViewController != nil }
        for _ in 0..<3 {
            #expect(try await screen.shot { _ in true }.share(of: .black) == 1, "Not all black as it comes")
        }
        try await screen.comesToRest()
        #expect(presented.presentedViewController != nil, "Nothing is over the sheet")
        let shot = try await screen.shot { _ in true }
        Attachment.record(shot.data, named: "\(kind)-over-a-sheet-capture.png")
        #expect(shot.share(of: .black) == 1, "Not all black with it up")

        over.showsSheet = false
        let after = try await screen.shot { $0.share(of: .black, in: sheet) < 0.02 }
        #expect(after.share(of: .black, in: sheet) < 0.02, "The black stays after it has gone")
        // A menu still shows after the sheet stops presenting it.
        let left = after.differences(from: before).count
        #expect(left == 0, "The sheet shows again with \(left) px of the other still over it")
        #expect(after.count(of: .page) == 0, "\(after.count(of: .page)) px of the mail in the shot")
    }

    private struct OverHost: View {
        let kind: OverSheet
        @Bindable var over: Paper
        @State private var photos: [PhotosPickerItem] = []

        var body: some View {
            switch kind {
            case .dialog:
                Color.white.confirmationDialog("Keep?", isPresented: $over.showsSheet, titleVisibility: .visible) { Button("Keep") {} }
            case .alert: Color.white.alert("Not saved", isPresented: $over.showsSheet) { Button("OK") {} }
            case .popover:
                Color.white.popover(isPresented: $over.showsSheet) { Text("Date").presentationCompactAdaptation(.popover) }
            case .menu: Color.white.overlay { MenuButton(isOpen: over.showsSheet).frame(width: 80, height: 40) }
            case .sheet: Color.white.sheet(isPresented: $over.showsSheet) { Color.white }
            case .photoPicker: Color.white.photosPicker(isPresented: $over.showsSheet, selection: $photos)
            }
        }
    }

    /// A button whose menu a test opens and closes, as no SwiftUI `Menu` can be.
    private struct MenuButton: UIViewRepresentable {
        let isOpen: Bool

        func makeUIView(context: Context) -> UIButton {
            let button = UIButton()
            button.menu = UIMenu(children: [UIAction(title: "sam@example.com") { _ in }])
            button.showsMenuAsPrimaryAction = true
            return button
        }

        func updateUIView(_ button: UIButton, context: Context) {
            if isOpen { button.performPrimaryAction() } else { button.contextMenuInteraction?.dismissMenu() }
        }
    }

    /// A second sheet of the app's pushes the first one back and makes it narrower. Around both, the mail is black, and the
    /// one on top shows.
    @Test func theMailAroundASheetOverASheetIsBlack() async throws {
        let paper = Paper(), second = Paper()
        let screen = try Screen(PaperHost(paper: paper) { PaperHost(paper: second) { Color.white } })
        defer { screen.close() }
        paper.showsSheet = true
        _ = try await screen.sheetAtRest()
        second.showsSheet = true
        let sheet = try await screen.sheetAtRest()
        let shot = try await screen.shot { $0.share(of: .black, in: sheet) < 0.02 }
        Attachment.record(shot.data, named: "two-sheets-over-mail-capture.png")
        #expect(shot.count(of: .page) == 0, "\(shot.count(of: .page)) px of the mail in the shot")
        #expect(shot.share(of: .black, in: sheet) < 0.02, "The sheet on top is black")
    }
}

/// Mail as large as the window, in the page's colour or in green, and whether a sheet is over it.
@MainActor
@Observable
private final class Paper {
    var isGreen = false
    var showsSheet = false
    var isCovered = false
}

/// Settings' wiring in `MainView`, over `paper`.
private struct PaperHost<Sheet: View>: View {
    @Bindable var paper: Paper
    @ViewBuilder let sheet: Sheet

    var body: some View {
        (paper.isGreen ? Color.green : TestIcon.color).redactedMail().ignoresSafeArea()
            .environment(\.mailIsCovered, paper.isCovered)
            .sheet(isPresented: $paper.showsSheet) { sheet.onSheetCovering { paper.isCovered = $0 } }
    }
}

/// Whether a host's views have the redactor `Screen` installs.
@MainActor
@Observable
private final class Marks {
    var areInstalled = false
}

/// A screen of mail over another, in the page's colour, which can be shown and sent away again.
@MainActor
private struct Leaving {
    @MainActor
    @Observable
    final class State {
        var path: [ThreadRoute] = []
        var showsCompose = false
    }

    let kind: MailScreenshotTests.LeavingScreen
    let mail: MailModel
    let thread: ThreadModel
    let compose: ComposeModel
    let state = State()

    init(_ kind: MailScreenshotTests.LeavingScreen) throws {
        self.kind = kind
        let store = try MailStore.inMemory()
        let page: MailScreenshotTests.FullPage = if case .preview(let page) = kind { page } else { .photo }
        try store.apply(SyncBatch(
            messages: [
                Fixture.message("m1", thread: "t-photo", minutes: 0, from: Fixture.ada, subject: "A photo for you"),
                Fixture.message("m2", thread: "t-page", minutes: 1, from: Fixture.bruno, subject: "This week on Hollow Lane"),
            ],
            bodyParts: [
                "m1": [MessagePart(partID: "0", mimeType: "text/plain", text: "Here it is.", size: 11), page.part],
                "m2": [MessagePart(partID: "0", mimeType: "text/html", text: Fixture.fullPage, size: Fixture.fullPage.utf8.count)],
            ],
            historyID: "100"))
        let cache = FakeAttachmentCache(bytes: ["m1": ["1": page.bytes]])
        mail = MailModel(store: store, syncer: ScriptedSyncer(), attachments: cache)
        thread = openThread(kind == .thread ? "t-page" : "t-photo", in: store, attachments: cache)
        compose = ComposeOpener(mail: mail).compose(nil)
    }

    func host(_ marks: Marks) -> some View { Host(leaving: self, state: state, marks: marks) }

    func show() async throws {
        switch kind {
        case .preview:
            let item = try #require(thread.messages.first)
            await thread.opener.open(try #require(AttachmentRow.rows(messageID: item.id, parts: item.bodyParts).first))
        case .thread:
            state.path = [ThreadRoute(threadID: thread.threadID)]
        case .compose:
            let file = FileManager.default.temporaryDirectory.appending(path: "Leaving-\(UUID().uuidString).png")
            defer { try? FileManager.default.removeItem(at: file) }
            try MailScreenshotTests.FullPage.photo.bytes.write(to: file)
            #expect(compose.attachFile(at: file))
            state.showsCompose = true
        }
    }

    func leave() {
        switch kind {
        case .preview: thread.opener.preview = nil
        case .thread: state.path = []
        case .compose: state.showsCompose = false
        }
    }

    private struct Host: View {
        let leaving: Leaving
        @Bindable var state: State
        let marks: Marks

        var body: some View {
            NavigationStack(path: $state.path) {
                Group {
                    if case .preview = leaving.kind { ThreadView(model: leaving.thread) } else { Text("Inbox") }
                }
                .navigationDestination(for: ThreadRoute.self) { _ in ThreadView(model: leaving.thread) }
            }
            .sheet(isPresented: $state.showsCompose) { ComposeView(model: leaving.compose) {} }
            .transformEnvironment(\.mailRedactor) { if !marks.areInstalled { $0 = nil } }
        }
    }
}

private extension Screen {
    /// Whether a sheet or a thread is on its way in or out.
    var isMoving: Bool {
        func moves(_ controller: UIViewController) -> Bool {
            controller.isBeingPresented || controller.isBeingDismissed || controller.transitionCoordinator != nil
                || controller.children.contains(where: moves) || controller.presentedViewController.map(moves) == true
        }
        return window.rootViewController.map(moves) == true
    }

    func startsToMove() async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !isMoving, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(isMoving, "The screen didn't start to move")
    }

    func comesToRest() async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while isMoving, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!isMoving, "The screen still moves")
    }

    /// Where the topmost sheet is once it has stopped.
    func sheetAtRest() async throws -> CGRect {
        try await startsToMove()
        try await comesToRest()
        var top = try #require(window.rootViewController?.presentedViewController)
        while let next = top.presentedViewController { top = next }
        return top.view.convert(top.view.bounds, to: window)
    }

    /// As `capture(until:)`, but measured by colour and place.
    func shot(until accept: (Shot) -> Bool) async throws -> Shot {
        var last: Shot?
        let deadline = ContinuousClock.now + .seconds(10)
        while last == nil || ContinuousClock.now < deadline {
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
            let window = self.window
            let attachment = BuggerScreenCapture.capture(scene: scene, includingWindow: { $0 === window })
            let shot = try Shot(data: try #require(attachment?.data), width: window.bounds.width)
            last = shot
            if accept(shot) { break }
        }
        return try #require(last)
    }
}

/// A capture's pixels, counted by colour in a part of the window.
private struct Shot {
    enum Colour { case black, page }

    let data: Data
    /// The colour of each pixel, or nil for any other.
    private let colours: [Colour?]
    /// Red, green, blue and alpha of each.
    private let bytes: Data
    private let columns: Int
    private let rows: Int
    private let scale: CGFloat

    /// `width` is the window's, in points.
    init(data: Data, width: CGFloat) throws {
        let image = try #require(UIImage(data: data)?.cgImage)
        let (columns, rows) = (image.width, image.height)
        let context = try #require(CGContext(
            data: nil, width: columns, height: rows, bitsPerComponent: 8, bytesPerRow: columns * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: columns, height: rows))
        let pixels = try #require(context.data).assumingMemoryBound(to: UInt8.self)
        self.data = data
        bytes = Data(bytes: pixels, count: columns * rows * 4)
        (self.columns, self.rows) = (columns, rows)
        scale = CGFloat(columns) / width
        colours = [Colour?](unsafeUninitializedCapacity: columns * rows) { buffer, count in
            for i in 0..<columns * rows {
                let red = pixels[i * 4], green = pixels[i * 4 + 1], blue = pixels[i * 4 + 2]
                let colour: Colour? =
                    if red < 8, green < 8, blue < 8 { .black }
                    // The page's own, dimmed or behind a bar's glass too.
                    else if red > 120, blue > 120, green < red / 2, green < blue / 2 { .page }
                    else { nil }
                buffer.initializeElement(at: i, to: colour)
            }
            count = columns * rows
        }
    }

    /// The pixels of `colour` in `region`, in points, or in the whole shot.
    func count(of colour: Colour, in region: CGRect? = nil) -> Int {
        let area = pixelArea(region)
        return colours.withUnsafeBufferPointer { colours in
            var count = 0
            for y in area.y {
                for x in area.x where colours[y * columns + x] == colour { count += 1 }
            }
            return count
        }
    }

    /// Where the pixels are that aren't the same in `other`, by more than rounding, in points.
    func differences(from other: Shot) -> [CGPoint] {
        bytes.withUnsafeBytes { mine in
            other.bytes.withUnsafeBytes { theirs in
                (0..<min(mine.count, theirs.count) / 4).filter { pixel in
                    (pixel * 4..<pixel * 4 + 3).contains { abs(Int(mine[$0]) - Int(theirs[$0])) > 2 }
                }
            }
        }
        .map { CGPoint(x: CGFloat($0 % columns) / scale, y: CGFloat($0 / columns) / scale) }
    }

    /// The bands of rows in `region`, each at least 10 points high, with a run of black over `width` points wide.
    func blackBands(in region: CGRect, widerThan width: CGFloat) -> Int {
        let area = pixelArea(region)
        var bands = 0, height = 0
        for y in area.y {
            var run = 0, longest = 0
            for x in area.x {
                run = colours[y * columns + x] == .black ? run + 1 : 0
                longest = max(longest, run)
            }
            height = CGFloat(longest) > width * scale ? height + 1 : 0
            if height == Int(10 * scale) { bands += 1 }
        }
        return bands
    }

    func share(of colour: Colour, in region: CGRect? = nil) -> Double {
        let area = pixelArea(region)
        return Double(count(of: colour, in: region)) / Double(max(area.x.count * area.y.count, 1))
    }

    private func pixelArea(_ region: CGRect?) -> (x: Range<Int>, y: Range<Int>) {
        guard let region else { return (0..<columns, 0..<rows) }
        func range(_ low: CGFloat, _ high: CGFloat, _ limit: Int) -> Range<Int> {
            let start = min(max(Int((low * scale).rounded()), 0), limit)
            return start..<max(start, min(Int((high * scale).rounded()), limit))
        }
        return (range(region.minX, region.maxX, columns), range(region.minY, region.maxY, rows))
    }
}

private extension Fixture {
    /// A page of `TestIcon.color`, longer than any screen.
    static let fullPage = "<html><body style='margin:0;background:#ff00ff'><div style='height:3000px'>Hollow Lane</div></body></html>"
}
