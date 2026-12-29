import Foundation
import GRDB
import MailFeature
import PillarAuth
import PillarAvatars
import PillarStore
import PillarSync
import Synchronization
import Testing
@testable import Pillar

/// The companies' logos and icons as the app's own models use them: at sign-out, at a launch whose list of shared
/// mailboxes has grown, and in the live app (decisions 0099, 0106 and 0135). `PillarAvatarsTests` has the rest.
@MainActor
@Suite(.timeLimit(.minutes(1)))
final class DomainIconsInTheAppTests {
    private static let news = EmailAddress(address: "news@shop.example.com")

    private let folder = FileManager.default.temporaryDirectory.appending(path: "IconsInTheApp-\(UUID().uuidString)")
    private let sites = RecordingSites { url in
        .image(url.path() == "/logo.svg" ? TestLogo.square : TestIcon.png(64, 64))
    }

    private struct Records: CompanyLogoRecords {
        func logoURL(for mainDomain: String) async throws -> URL? { URL(string: "https://\(mainDomain)/logo.svg") }
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    /// As a launch makes them, on the same folder each time.
    private func mail(
        _ store: MailStore, records: Records? = nil, sites: RecordingSites? = nil
    ) throws -> (MailModel, DomainIcons) {
        let icons = DomainIcons(
            store: store, fetcher: DomainIconFetcher(transport: sites ?? self.sites), logoRecords: records, folder: folder,
            isOnline: { true })
        return (MailModel(
            store: store, syncer: ScriptedSyncer(), attachments: FakeAttachmentCache(), sender: FakeMailSender(),
            drafts: .temporary(), domainIcons: icons), icons)
    }

    private func add(_ id: String, thread: String = "t", from sender: EmailAddress = news, to store: MailStore) throws {
        try store.apply(SyncBatch(messages: [Message(
            id: id, threadID: thread, internalDate: .now, labelIDs: [PillarStore.Label.inboxID], snippet: "",
            headers: MessageHeaders(subject: "Sale", from: sender), dmarcVerdict: .pass)]))
    }

    private func open(_ id: String, in store: MailStore, _ icons: DomainIcons) throws {
        icons.opened(try store.recordOpenedDomains(messageIDs: [id], at: .now) { _ in false })
    }

    private func waitForPicture(in store: MailStore) async throws {
        try await wait("a picture to land on disk", seen: { "Sites asked: \(sites.urls)" }) {
            (try? store.picturesFound()) == 1
        }
    }

    /// Long enough for a request that shouldn't happen to have happened.
    private func settle() async throws { try await Task.sleep(for: .milliseconds(300)) }

    // MARK: Sign-out

    /// Where a picture comes from: the usual paths, the company's record, or its home page (decision 0161).
    enum Source: CaseIterable { case icon, logo, homePage }

    /// Sign-out removes the file and the answer, and what an avatar had of it in memory. The next account's first open asks
    /// afresh.
    @Test(arguments: Source.allCases)
    func signOutRemovesThePictureAndTheAnswer(source: Source) async throws {
        let store = try MailStore.inMemory()
        let paths = switch source {
        case .icon: ["/apple-touch-icon.png"]
        case .logo: ["/logo.svg"]
        case .homePage: ["/apple-touch-icon.png", "/favicon.ico", "/", "/named.png"]
        }
        let urls = paths.map { "https://example.com" + $0 }
        let color = source == .logo ? TestLogo.color : TestIcon.color
        let sites = source != .homePage ? sites : RecordingSites { url in
            switch url.path() {
            case "/": .page("<link rel=icon href=/named.png>")
            case "/named.png": .image(TestIcon.png(64, 64))
            default: .missing
            }
        }
        let (mail, icons) = try mail(store, records: source == .logo ? Records() : nil, sites: sites)
        try add("m", to: store)
        try open("m", in: store, icons)
        try await waitForPicture(in: store)
        #expect(try await avatarOnScreen(Self.news, icons: icons) { $0.count(color) > 500 }.count(color) > 500)

        try await mail.eraseAll()

        #expect(!FileManager.default.fileExists(atPath: folder.path(percentEncoded: false)))
        #expect(try store.picturesFound() == 0)
        #expect(try await avatarOnScreen(Self.news, icons: icons, settling: .milliseconds(300)).count(color) == 0)
        try open("m", in: store, icons)
        try await settle()
        #expect(sites.urls == urls, "Asked with the mail gone")

        try add("m", to: store)
        try open("m", in: store, icons)
        try await waitForPicture(in: store)
        #expect(sites.urls == urls + urls)
    }

    /// A syncer that takes until `release()` to stop, as one busy with a store write does.
    private final class SlowToStop: MailSyncing {
        private let state = Mutex((isStopping: false, isReleased: false))
        var isStopping: Bool { state.withLock { $0.isStopping } }

        func release() { state.withLock { $0.isReleased = true } }
        func sync() async throws -> SyncEngine.Outcome { .full }
        func cancelSync() async {}
        func cancel() async {
            state.withLock { $0.isStopping = true }
            while !state.withLock({ $0.isReleased }) { await RecordingSites.hold(for: .milliseconds(5)) }
        }
    }

    /// The inbox changes while a sign-out waits for the sync to stop, with the mail still stored (decision 0157). Nobody is
    /// asked, even if the erase then fails and leaves the mail. The next sign-in erases it, and lookups work again.
    @Test(arguments: [false, true])
    func theInboxChangingDuringASignOutAsksNobody(eraseFails: Bool) async throws {
        let store = try MailStore.inMemory(), syncer = SlowToStop()
        let icons = DomainIcons(
            store: store, fetcher: DomainIconFetcher(transport: sites), folder: folder, isOnline: { true })
        let mail = MailModel(
            store: store, syncer: syncer, attachments: FakeAttachmentCache(), sender: FakeMailSender(),
            drafts: .temporary(), domainIcons: icons)
        try store.replaceSendAs([SendAsAddress(address: "sam@own.example", isPrimary: true, isDefault: true)])
        try add("m", to: store)
        if eraseFails {
            let writer = try #require(store.reader as? any DatabaseWriter)
            try await writer.write { db in
                try db.execute(sql: """
                    CREATE TRIGGER keepMail BEFORE DELETE ON message BEGIN SELECT RAISE(ABORT, 'kept'); END
                    """)
            }
        }
        icons.isActive = true
        let auth = AppEnvironment.makeAuth(arguments: ["--pillar-fake-auth=signed-in"], info: [:], environment: [:],
                                           onSignOut: { try await mail.eraseAll() })
        await auth.start()
        let signOut = Task { await auth.signOut() }
        try await wait("the sign-out to wait for the sync") { syncer.isStopping }
        icons.inboxChanged()
        try await settle()
        #expect(sites.urls.isEmpty)
        syncer.release()
        await signOut.value
        icons.inboxChanged()
        try await settle()
        #expect(sites.urls.isEmpty && !auth.isSignedIn && (auth.state != .signedOut(nil)) == eraseFails)

        try await (store.reader as? any DatabaseWriter)?.write { try $0.execute(sql: "DROP TRIGGER IF EXISTS keepMail") }
        await auth.signIn()
        try store.replaceSendAs([SendAsAddress(address: "sam@own.example", isPrimary: true, isDefault: true)])
        try add("next", from: EmailAddress(address: "news@next.example"), to: store)
        icons.inboxChanged()
        try await wait("the lookup") { sites.urls == ["https://next.example/apple-touch-icon.png"] }
    }

    // MARK: A longer list

    /// The list of shared mailboxes grew after mail from two domains was opened (decision 0124): one whose company's icon
    /// is on the phone, and one that was never asked. The next launch forgets both, shows neither an icon and asks nobody
    /// when their mail is opened again.
    @Test func aDomainListedAfterItWasRecordedShowsNoIconAndAsksNothing() async throws {
        let store = try MailStore.inMemory()
        let hidden = EmailAddress(address: "hidden@privaterelay.appleid.com"), icloud = EmailAddress(address: "ada@icloud.com")
        try add("m1", from: hidden, to: store)
        try add("m2", from: icloud, to: store)
        try add("m3", thread: "other", to: store)
        // Before either was listed.
        let (_, earlier) = try mail(store)
        try open("m1", in: store, earlier)
        try await waitForPicture(in: store)
        _ = try store.recordOpenedDomains(messageIDs: ["m2"], at: .now) { _ in false }
        let asked = ["https://appleid.com/apple-touch-icon.png"]
        #expect(sites.urls == asked)

        let (mail, icons) = try mail(store)
        #expect(try await store.reader.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM openedDomain") } == 0)
        for sender in [hidden, icloud] {
            let avatar = try await avatarOnScreen(sender, icons: icons, settling: .milliseconds(300))
            #expect(avatar.count(TestIcon.color) == 0, "\(sender.address)")
        }
        let thread = mail.thread(for: ThreadRoute(threadID: "t"))
        #expect(thread.verifiedMessageIDs.count == 2)
        await thread.recordOpenedDomains(of: thread.verifiedMessageIDs)
        try await settle()
        #expect(sites.urls == asked)

        // The same open of a domain that isn't listed asks, so it was the list that held it back.
        let other = mail.thread(for: ThreadRoute(threadID: "other"))
        await other.recordOpenedDomains(of: other.verifiedMessageIDs)
        try await wait("the unlisted domain to be asked") { sites.urls.count == 2 }
    }

    // MARK: The live app

    /// The app's own wiring hands its source of records on: the logo is fetched and shown, and no icon is asked for.
    @Test func theLiveAppLooksForTheLogoFirst() async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let storeURL = folder.appending(path: "Mail.sqlite")
        // As `makeMail` calls it for the live app, but for the folders, the transport, the records and the network's state.
        let mail = AppEnvironment.mail(
            storeURL: storeURL, client: GmailClient(tokens: StubTokens()), attachmentsFolder: folder.appending(path: "Attachments"),
            draftURL: folder.appending(path: "Draft.json"), iconFetcher: DomainIconFetcher(transport: sites),
            logoRecords: Records(), isOnline: { true })
        let icons = try #require(mail.domainIcons)
        let store = try MailStore(url: storeURL)
        try add("m", to: store)
        try open("m", in: store, icons)
        try await waitForPicture(in: store)
        let avatar = try await avatarOnScreen(Self.news, icons: icons) { $0.count(TestLogo.color) > 500 }
        #expect(avatar.count(TestLogo.color) > 500 && avatar.count(TestIcon.color) == 0)
        #expect(sites.urls == ["https://example.com/logo.svg"])
    }

    private struct StubTokens: AccessTokenProvider {
        func accessToken() async throws -> String { throw URLError(.userAuthenticationRequired) }
    }
}
