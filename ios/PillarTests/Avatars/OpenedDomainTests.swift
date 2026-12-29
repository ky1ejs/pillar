import Foundation
import GRDB
import MailFeature
import PillarAvatars
import PillarContacts
import PillarStore
import SwiftUI
import Testing
import UIKit
@testable import Pillar
@testable import PillarSync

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

    /// `isInUse`: whether the app is, so that the sync has the companies in the inbox looked up (decision 0157).
    private func syncedMail(
        _ client: GmailClient, sites: RecordingSites? = nil, isInUse: Bool = false
    ) async throws -> MailModel {
        let store = try MailStore.inMemory()
        let icons = sites.map { sites in
            DomainIcons(
                store: store, fetcher: DomainIconFetcher(transport: sites),
                folder: FileManager.default.temporaryDirectory.appending(path: "OpenedDomainIcons-\(UUID().uuidString)"),
                isOnline: { true })
        }
        icons?.isActive = isInUse
        let syncer = SyncEngine(
            client: client, store: store, onVerifiedMail: { Task { @MainActor in icons?.inboxChanged() } })
        let mail = MailModel(
            store: store, syncer: syncer, attachments: FakeAttachmentCache(),
            sender: FakeMailSender(), drafts: .temporary(), gmailSearch: GmailThreadSearch(client: client, store: store),
            threadFetcher: ThreadFetcher(client: client, store: store), domainIcons: icons)
        await mail.refresh()
        #expect(mail.lastFailureDiagnostic == nil && !mail.threads.isEmpty)
        return mail
    }

    /// Shows the thread as the inbox does, with the app in `phase`, until `condition` holds or 30 seconds pass.
    private func show(
        _ thread: ThreadModel, phase: ScenePhase = .active, until condition: () throws -> Bool
    ) async throws {
        let host = try ImageHost()
        defer { host.close() }
        let controller = UIHostingController(
            rootView: NavigationStack { ThreadView(model: thread) }.environment(\.scenePhase, phase))
        host.window.rootViewController = controller
        controller.view.layoutIfNeeded()
        let deadline = ContinuousClock.now + .seconds(30)
        while try !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    }

    /// Verified mail from an address at a domain anyone can have one at, in a thread of its own.
    private func addSharedMailboxMail(to store: MailStore) throws {
        try store.apply(SyncBatch(messages: [Message(
            id: "shared", threadID: "t-shared", internalDate: .now, labelIDs: [Label.inboxID], snippet: "",
            headers: MessageHeaders(subject: "Hello", from: EmailAddress(address: "someone@example.gmail.com")),
            dmarcVerdict: .pass)]))
    }

    private func thread(_ id: String, _ mail: MailModel) -> ThreadModel {
        mail.thread(for: ThreadRoute(threadID: id))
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

        try addSharedMailboxMail(to: store)
        let shared = thread("t-shared", mail)
        #expect(shared.verifiedMessageIDs == ["shared"])
        await shared.recordOpenedDomains(of: shared.verifiedMessageIDs)
        #expect(try openedDomains(store).isEmpty, "A shared mailbox's domain")
    }

    /// Decision 0106: an open of a company's verified mail asks its main domain, and only it, for an icon (decision
    /// 0131). A second open asks nothing.
    @Test func openingAVerifiedCompanysMailAsksItsMainDomainForAnIcon() async throws {
        defer { FakeGmailServer.serve(.offline) }
        let sites = RecordingSites { _ in .image(TestIcon.png(64, 64)) }
        let mail = try await syncedMail(fakeClient(), sites: sites)
        let icons = try #require(mail.domainIcons), store = mail.store
        #expect(sites.requests.isEmpty)

        try await show(mail.thread(for: ThreadRoute(threadID: "t-news"))) { try store.picturesFound() > 0 }
        #expect(sites.urls == ["https://example.com/apple-touch-icon.png"])
        let avatar = try await avatarOnScreen(EmailAddress(address: "news@gazette.example.com"), icons: icons) {
            $0.count(TestIcon.color) > 500
        }
        #expect(avatar.count(TestIcon.color) > 500, "The icon doesn't show")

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
        try addSharedMailboxMail(to: mail.store)
        for thread in [thread("t-receipt", mail), thread("t-garden", mail), thread("t-shared", mail)] {
            let start = ContinuousClock.now
            try await show(thread) { ContinuousClock.now - start > .milliseconds(300) }
        }
        #expect(sites.urls.isEmpty)
    }

    /// The first sync has the one verified company's main domain asked (decision 0157). Showing its row, another sync and a
    /// search ask nobody more.
    @Test func theInboxASyncAndASearchRecordNothing() async throws {
        defer { FakeGmailServer.serve(.offline) }
        let sites = RecordingSites { _ in .image(TestIcon.png(64, 64)) }
        let mail = try await syncedMail(fakeClient(), sites: sites, isInUse: true)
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
        let deadline = ContinuousClock.now + .seconds(30)
        while mail.search.gmailState != .answered || mail.search.results.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(mail.search.results.map(\.id) == ["t-news"])
        #expect(mail.search.results.map(\.avatarVerdict) == [.pass])
        try await Task.sleep(for: .milliseconds(300))
        #expect(try openedDomains(mail.store).isEmpty)
        #expect(sites.urls == ["https://example.com/apple-touch-icon.png"])
        try await mail.eraseAll()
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

    /// Contacts denied, no picture kept and every site and logo record out of reach, then Gmail too, on the same store:
    /// initials in the first frame of the inbox and of a thread, and still once the lookups have failed, with no error but
    /// the inbox's own note once Gmail can't be reached. No failure is kept as an answer. Built as the fake-data mode builds
    /// its mail.
    @Test func withNoContactsAndNoNetworkEveryAvatarShowsInitials() async throws {
        defer { FakeGmailServer.serve(.offline) }
        let folder = FileManager.default.temporaryDirectory.appending(path: "NoNetwork-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let arguments = ["--pillar-fake-contacts=denied", "--pillar-fake-icons=unreachable"]
        let earlier = FakeDomainIconTransport.requests.count
        for mode in [FakeGmailServer.Mode.companies, .offline] {
            let mail = AppEnvironment.mail(
                storeURL: folder.appending(path: "Mail.sqlite"), client: fakeClient(mode), accountID: { "account" },
                attachmentsFolder: folder.appending(path: "Attachments"), draftURL: folder.appending(path: "Draft.json"),
                contacts: FakeContacts(arguments: arguments),
                iconFetcher: DomainIconFetcher(transport: FakeDomainIconTransport(arguments: arguments)),
                logoRecords: FakeCompanyLogos(arguments: arguments), isOnline: { true })
            // So that the inbox's own lookups fail too.
            mail.domainIcons?.isActive = true
            await mail.refresh()
            #expect((mail.syncNote == nil) == (mode == .companies), "\(mode): \(mail.syncNote ?? "no note")")
            #expect(mail.threads.count == 8)
            try await expectInitials(mail.threads.map(\.avatarSender), in: InboxView(mail: mail), mail, "\(mode)-inbox")
            // Three companies, and a contact with a photo at the first.
            for id in ["t-logo", "t-icon", "t-page", "t-contact"] {
                let thread = mail.thread(for: ThreadRoute(threadID: id))
                try await expectInitials(
                    thread.messages.map(\.message.headers.from), in: ThreadView(model: thread), mail, "\(mode)-\(id)")
            }
            #expect(FakeDomainIconTransport.requests.count > earlier, "No site was tried")
            #expect(try mail.store.picturesFound() == 0)
            let answers = try await mail.store.reader.read { db in
                try Int.fetchOne(db, sql: """
                    SELECT (SELECT count(*) FROM companyLogo WHERE hasLogo IS NOT NULL)
                        + (SELECT count(*) FROM iconHost WHERE result IS NOT NULL)
                        + (SELECT count(*) FROM homePage WHERE result IS NOT NULL)
                        + (SELECT count(*) FROM openedDomain WHERE iconResult IS NOT NULL)
                    """)
            }
            #expect(answers == 0, "A failure was kept as an answer")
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
            for (color, same) in Dictionary(grouping: senders, by: { DrawnInitials(sender: $0).color }) {
                // A 40-point circle covers 1,257 square points, and its letters and edge leave about 0.7 of it in its colour.
                let circles = Double(pixels.count(color)) / 1_257
                #expect(circles > Double(same.count) * 0.6 && circles <= Double(same.count),
                        "\(name), \(moment): \(circles) circles for \(same.map(\.address))")
            }
        }
        #expect(host.window.rootViewController?.presentedViewController == nil, "\(name) shows an alert")
    }
}
