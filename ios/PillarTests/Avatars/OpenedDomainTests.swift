import Foundation
import GRDB
import PillarStore
import SwiftUI
import Testing
import UIKit
@testable import Pillar
@testable import PillarSync

/// The bundled list of domains where anyone can have an address (decision 0099).
struct SharedMailboxDomainsTests {
    @Test func aListedDomainMatchesInAnyCaseWithATrailingDotAndBySubdomain() {
        let list = SharedMailboxDomains(text: """
            # A comment
            mailbox.example.com   # Anyone can have an address
            """)
        for domain in ["mailbox.example.com", "MailBox.Example.COM", "mailbox.example.com.", "ada.mailbox.example.com"] {
            #expect(list.contains(domain), "\(domain)")
        }
        for domain in ["example.com", "notmailbox.example.com", "mailbox.example.com.example.net", ""] {
            #expect(!list.contains(domain), "\(domain)")
        }
    }

    @Test func theShippedListHoldsTheWellKnownServicesAndNoLineIsSkipped() throws {
        let list = try #require(SharedMailboxDomains.bundled)
        for domain in ["gmail.com", "googlemail.com", "outlook.com", "hotmail.com", "live.com", "yahoo.com", "icloud.com",
                       "me.com", "aol.com", "proton.me", "gmx.net", "fastmail.com", "GMAIL.com.",
                       "outlook.cz", "live.de", "hotmail.nl", "yahoo.com.mx", "myyahoo.com", "ada.outlook.com.gr"] {
            #expect(list.contains(domain), "\(domain)")
        }
        #expect(!list.contains("example.com") && !list.contains("com"))

        let url = try #require(Bundle.main.url(forResource: "SharedMailboxDomains", withExtension: "txt"))
        let text = try String(contentsOf: url, encoding: .utf8)
        let lines = text.split(whereSeparator: \.isNewline)
            .map { $0.prefix { $0 != "#" }.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        #expect(TrackerHosts(text: text).hosts == lines, "A line isn't a plain domain, or is there twice")
        #expect(lines.allSatisfy { $0.contains(".") }, "A one-label line would cover a whole top-level domain")
    }
}

/// Opening mail records its verified company domain, and nothing else does (decision 0099), on the fake-data mode's
/// Gmail: the newsletter passes, the receipt fails and the garden club's mail has no result. In `MailModelTests`,
/// which runs alone, since these switch the fake's one mode for the whole process.
extension MailModelTests {
    /// Which domains the store holds as opened, sorted.
    private func openedDomains(_ store: MailStore) throws -> [String] {
        try store.reader.read { try String.fetchAll($0, sql: "SELECT domain FROM openedDomain ORDER BY domain") }
    }

    private func fakeClient(_ mode: FakeGmailServer.Mode = .fixture) -> GmailClient {
        GmailClient(tokens: FixedToken(), baseURL: FakeGmailServer.baseURL, session: FakeGmailServer.start(mode))
    }

    private func syncedMail(_ client: GmailClient, sites: RecordingSites? = nil) async throws -> MailModel {
        let store = try MailStore.inMemory()
        let icons = sites.map { sites in
            DomainIcons(
                store: store, fetcher: DomainIconFetcher(transport: sites),
                folder: FileManager.default.temporaryDirectory.appending(path: "OpenedDomainIcons-\(UUID().uuidString)"),
                isOnline: { true })
        }
        let mail = MailModel(
            store: store, syncer: SyncEngine(client: client, store: store), attachments: FakeAttachmentCache(),
            sender: FakeMailSender(), drafts: .temporary(), gmailSearch: GmailThreadSearch(client: client, store: store),
            threadFetcher: ThreadFetcher(client: client, store: store), domainIcons: icons)
        await mail.refresh()
        #expect(mail.syncError == nil && !mail.threads.isEmpty)
        return mail
    }

    /// Shows the thread as the inbox does, with the app in `phase`, until `condition` holds or about 5 seconds pass.
    private func show(
        _ thread: ThreadModel, phase: ScenePhase = .active, until condition: () throws -> Bool
    ) async throws {
        let host = try ImageHost()
        defer { host.close() }
        let controller = UIHostingController(
            rootView: NavigationStack { ThreadView(model: thread) }.environment(\.scenePhase, phase))
        host.window.rootViewController = controller
        controller.view.layoutIfNeeded()
        for _ in 0..<500 where try !condition() { try await Task.sleep(for: .milliseconds(10)) }
    }

    private func thread(_ id: String, _ mail: MailModel, shared: SharedMailboxDomains? = .bundled) -> ThreadModel {
        ThreadModel(threadID: id, store: mail.store, attachments: mail.attachments, verdictFetcher: mail.threadFetcher,
                    sharedMailboxes: shared, domainIcons: mail.domainIcons)
    }

    @Test func theFakeServersMailCarriesAPassAFailureAndNoResult() async throws {
        defer { FakeGmailServer.serve(.offline) }
        let client = fakeClient()
        let mail = try await syncedMail(client)
        func verdicts(_ id: String) -> [DMARCVerdict] { thread(id, mail).messages.map(\.message.dmarcVerdict) }
        #expect(verdicts("t-news") == [.pass])
        #expect(verdicts("t-receipt") == [.notPass])
        #expect(verdicts("t-garden") == [.unknown])
    }

    @Test func openingAVerifiedCompanysMailRecordsItsDomain() async throws {
        defer { FakeGmailServer.serve(.offline) }
        let mail = try await syncedMail(fakeClient())
        let before = Date.now
        let store = mail.store

        try await show(thread("t-news", mail)) { try !openedDomains(store).isEmpty }

        #expect(try openedDomains(store) == ["gazette.example.com"])
        let date = try #require(try await store.reader.read { try Int64.fetchOne($0, sql: "SELECT openedAt FROM openedDomain") })
        #expect(date >= Int64(before.timeIntervalSince1970 * 1000) - 1)
        #expect(date <= Int64(Date.now.timeIntervalSince1970 * 1000) + 1)

        try await mail.eraseAll()
        #expect(try openedDomains(store).isEmpty)
    }

    /// The failing receipt, the garden club's mail with no result, a shared mailbox's verified mail and the account's
    /// own record nothing as they open.
    @Test func openingAnyOtherMailRecordsNothing() async throws {
        defer { FakeGmailServer.serve(.offline) }
        let mail = try await syncedMail(fakeClient())
        let store = mail.store
        try store.apply(SyncBatch(messages: [
            Message(id: "own", threadID: "t-own", internalDate: .now, labelIDs: ["SENT", Label.inboxID], snippet: "",
                    headers: MessageHeaders(
                        subject: "Note to self", from: EmailAddress(address: "sam@company.example.com")),
                    dmarcVerdict: .pass),
        ]))
        for id in ["t-receipt", "t-garden", "t-own"] {
            let thread = thread(id, mail)
            #expect(!thread.messages.isEmpty)
            await thread.fetchMissingVerdicts()
            await thread.recordOpenedDomains(of: thread.messages.map(\.id))
            #expect(try openedDomains(store).isEmpty, "\(id)")
        }

        let news = thread("t-news", mail, shared: SharedMailboxDomains(text: "gazette.example.com"))
        #expect(news.verifiedMessageIDs == ["m-news-1"])
        await news.recordOpenedDomains(of: news.verifiedMessageIDs)
        #expect(try openedDomains(store).isEmpty, "A shared mailbox's domain")

        // With no list to tell them apart, no domain counts as a company's.
        let unlisted = thread("t-news", mail, shared: nil)
        await unlisted.recordOpenedDomains(of: unlisted.verifiedMessageIDs)
        #expect(try openedDomains(store).isEmpty, "No list")
    }

    /// Decision 0106: an open of a company's verified mail asks its main domain, and only it, for an icon (decision
    /// 0131). A second open asks nothing.
    @Test func openingAVerifiedCompanysMailAsksItsMainDomainForAnIcon() async throws {
        defer { FakeGmailServer.serve(.offline) }
        let sites = RecordingSites { _ in .image(TestIcon.png(64, 64)) }
        let mail = try await syncedMail(fakeClient(), sites: sites)
        let icons = try #require(mail.domainIcons)
        #expect(sites.requests.isEmpty)

        try await show(mail.thread(for: ThreadRoute(threadID: "t-news"))) { icons.version > 0 }
        #expect(sites.urls == ["https://example.com/apple-touch-icon.png"])
        #expect(await icons.icon(for: "gazette.example.com") != nil)

        let start = ContinuousClock.now
        try await show(mail.thread(for: ThreadRoute(threadID: "t-news"))) { ContinuousClock.now - start > .milliseconds(300) }
        #expect(sites.requests.count == 1)
        try await mail.eraseAll()
    }

    /// The receipt fails DMARC, the garden club's mail has no result, and the last is a shared mailbox's.
    @Test func openingAnyOtherMailAsksNobodyForAnIcon() async throws {
        defer { FakeGmailServer.serve(.offline) }
        let sites = RecordingSites { _ in .image(TestIcon.png(64, 64)) }
        let mail = try await syncedMail(fakeClient(), sites: sites)
        for thread in [thread("t-receipt", mail), thread("t-garden", mail),
                       thread("t-news", mail, shared: SharedMailboxDomains(text: "gazette.example.com"))] {
            let start = ContinuousClock.now
            try await show(thread) { ContinuousClock.now - start > .milliseconds(300) }
        }
        #expect(sites.urls.isEmpty)
    }

    /// Neither do they ask anyone for an icon (decision 0106), though the rows show avatars.
    @Test func theInboxASyncAndASearchRecordNothing() async throws {
        defer { FakeGmailServer.serve(.offline) }
        let sites = RecordingSites { _ in .image(TestIcon.png(64, 64)) }
        let mail = try await syncedMail(fakeClient(), sites: sites)
        let host = try ImageHost()
        defer { host.close() }
        let controller = UIHostingController(rootView: NavigationStack { InboxView(mail: mail) }
            .environment(\.scenePhase, .active).environment(\.domainIcons, mail.domainIcons))
        host.window.rootViewController = controller
        controller.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(300))
        await mail.refresh()

        mail.search.allMail = true
        mail.search.setEditing(true)
        mail.search.text = "Hollow"
        for _ in 0..<500 where mail.search.gmailState != .answered || mail.search.results.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(mail.search.results.map(\.id) == ["t-news"])
        #expect(mail.search.results.map(\.avatarVerdict) == [.pass])
        try await Task.sleep(for: .milliseconds(100))
        #expect(try openedDomains(mail.store).isEmpty)
        #expect(sites.requests.isEmpty)
    }

    /// A push can sync mail into a thread left on screen while the app isn't in use. It counts once the app is.
    @Test func aThreadLeftOpenBehindAnotherAppRecordsNothing() async throws {
        defer { FakeGmailServer.serve(.offline) }
        let mail = try await syncedMail(fakeClient())
        let start = ContinuousClock.now
        try await show(thread("t-news", mail), phase: .background) { ContinuousClock.now - start > .milliseconds(300) }
        #expect(try openedDomains(mail.store).isEmpty)
    }

    /// Mail stored before the verdict was read: opened offline it shows as ever and records nothing; opened with a
    /// connection, its verdict is fetched and its domain recorded.
    @Test func olderMailIsVerifiedAsItOpensWithAConnection() async throws {
        defer { FakeGmailServer.serve(.offline) }
        let folder = FileManager.default.temporaryDirectory.appending(path: "OpenedDomains-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "Mail.sqlite")
        let client = fakeClient()
        let store = try MailStore(url: url)
        let engine = SyncEngine(client: client, store: store)
        try await engine.sync()
        // The sync leaves the send-as refresh running, and it writes the store. Wait for it to end: the queue below
        // sets no busy timeout, so it would fail with "database is locked" if the refresh were writing.
        await engine.sendAsRefreshEnded()
        let queue = try DatabaseQueue(path: url.path(percentEncoded: false))
        try await queue.write { try $0.execute(sql: "UPDATE message SET dmarcVerdict = NULL") }
        try queue.close()
        let mail = MailModel(
            store: store, syncer: SyncEngine(client: client, store: store), attachments: FakeAttachmentCache(),
            sender: FakeMailSender(), drafts: .temporary(), threadFetcher: ThreadFetcher(client: client, store: store))
        func open() -> ThreadModel { mail.thread(for: ThreadRoute(threadID: "t-news")) }

        FakeGmailServer.serve(.offline)
        let offline = open()
        let shown = offline.messages
        await offline.fetchMissingVerdicts()
        #expect(offline.messages == shown && shown.map(\.message.dmarcVerdict) == [.unknown])
        #expect(offline.fetchState == .idle)
        #expect(try store.messagesWithoutVerdict(inThread: "t-news").count == 1)

        FakeGmailServer.serve(.fixture)
        try await show(open()) { try !openedDomains(store).isEmpty }
        #expect(try openedDomains(store) == ["gazette.example.com"])
        #expect(try store.messagesWithoutVerdict(inThread: "t-news").isEmpty)
    }

    /// Contacts denied, no icon kept and every site out of reach, then Gmail too, on the same store: initials in the first
    /// frame of the inbox and of a thread, and still once the lookups have failed, with no error but the inbox's own note
    /// once Gmail can't be reached. Built as the fake-data mode builds its mail.
    @Test func withNoContactsAndNoNetworkEveryAvatarShowsInitials() async throws {
        defer { FakeGmailServer.serve(.offline) }
        let folder = FileManager.default.temporaryDirectory.appending(path: "NoNetwork-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let arguments = ["--pillar-fake-contacts=denied", "--pillar-fake-icons=unreachable"]
        for mode in [FakeGmailServer.Mode.avatars, .offline] {
            let mail = AppEnvironment.mail(
                storeURL: folder.appending(path: "Mail.sqlite"), client: fakeClient(mode), accountID: { "account" },
                attachmentsFolder: folder.appending(path: "Attachments"), draftURL: folder.appending(path: "Draft.json"),
                contacts: FakeContacts(arguments: arguments),
                iconFetcher: DomainIconFetcher(transport: FakeDomainIconTransport(arguments: arguments)), isOnline: { true })
            await mail.refresh()
            #expect((mail.syncNote == nil) == (mode == .avatars), "\(mode): \(mail.syncNote ?? "no note")")
            #expect(mail.threads.count == 9)
            try await expectInitials(mail.threads.map(\.avatarSender), in: InboxView(mail: mail), mail, "\(mode)-inbox")
            // Two companies, then two contacts, one of them with a photo.
            for id in ["t-fernway", "t-news", "t-lunch"] {
                let thread = mail.thread(for: ThreadRoute(threadID: id))
                try await expectInitials(
                    thread.messages.map(\.message.headers.from), in: ThreadView(model: thread), mail, "\(mode)-\(id)")
            }
            #expect(FakeDomainIconTransport.requests.contains { $0.hasPrefix("https://example.com/") }, "No site was tried")
            #expect(mail.domainIcons?.version == 0)
        }
    }

    /// `view` shows each sender's initials, by the area their circles' colours fill, at once and after half a second, and
    /// no alert. A photo or an icon would take a circle's place.
    private func expectInitials(_ senders: [EmailAddress], in view: some View, _ mail: MailModel, _ name: String) async throws {
        let host = try ImageHost()
        defer { host.close() }
        // Tall enough for every row.
        host.window.frame = CGRect(x: 0, y: 0, width: 390, height: 1_200)
        host.window.rootViewController = UIHostingController(rootView: NavigationStack { view }
            .environment(\.scenePhase, .active).environment(\.contactPhotos, mail.contactPhotos)
            .environment(\.domainIcons, mail.domainIcons))
        let format = UIGraphicsImageRendererFormat()
        (format.scale, format.preferredRange) = (1, .standard)
        for moment in ["at once", "later"] {
            if moment == "later" { try await Task.sleep(for: .milliseconds(500)) }
            host.window.layoutIfNeeded()
            let image = UIGraphicsImageRenderer(bounds: host.window.bounds, format: format).image { _ in
                host.window.drawHierarchy(in: host.window.bounds, afterScreenUpdates: true)
            }
            Attachment.record(try #require(image.pngData()), named: "\(name)-\(moment).png")
            let pixels = try Pixels(image)
            for (color, same) in Dictionary(grouping: senders, by: { InitialsAvatar(sender: $0).color }) {
                // A 40-point circle covers 1,257 square points, and its letters and edge leave about 0.7 of it in its colour.
                let circles = Double(pixels.count(color)) / 1_257
                #expect(circles > Double(same.count) * 0.6 && circles <= Double(same.count),
                        "\(name), \(moment): \(circles) circles for \(same.map(\.address))")
            }
        }
        #expect(host.window.rootViewController?.presentedViewController == nil, "\(name) shows an alert")
    }
}
