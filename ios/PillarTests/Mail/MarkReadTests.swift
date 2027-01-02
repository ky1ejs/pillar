import Foundation
import MailFeature
import PillarAuth
import PillarStore
import PillarSync
import SwiftUI
import Testing
@testable import Pillar

/// Opening a thread marks it read (decision 0164), through the thread view as the inbox shows it.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct MarkReadTests {
    private static let unread: Set<String> = [PillarStore.Label.inboxID, PillarStore.Label.unreadID]

    private static func message(_ id: String, minutes: Double, labels: Set<String> = unread) -> Message {
        Message(id: id, threadID: "t1", internalDate: Date(timeIntervalSince1970: 1_797_000_000 + minutes * 60),
                labelIDs: labels, snippet: "",
                headers: MessageHeaders(subject: "Lunch", from: EmailAddress(address: "ada@example.com")))
    }

    private struct Fixture {
        let mail: MailModel
        let syncer: MarkingSyncer
        let triage: ThreadTriageActions
        let thread: ThreadModel
    }

    private func fixture() async throws -> Fixture {
        let store = try MailStore.inMemory()
        try store.apply(SyncBatch(messages: [
            Self.message("m1", minutes: 0, labels: [PillarStore.Label.inboxID]), Self.message("m2", minutes: 1),
        ]))
        let syncer = MarkingSyncer(store: store)
        let mail = MailModel(store: store, syncer: syncer)
        let auth = AuthModel(
            setup: .configured(google: FakeGoogleSignInClient(), service: TestMailService()),
            secrets: InMemorySecretStore(), onSignOut: {})
        await auth.start()
        await auth.signIn()
        let triage = ThreadTriageActions(auth: auth, mail: mail, accountID: try #require(auth.mailAccountID))
        return Fixture(mail: mail, syncer: syncer, triage: triage, thread: mail.thread(for: ThreadRoute(threadID: "t1")))
    }

    private func view(_ fixture: Fixture, phase: ScenePhase = .active, restored: Bool = true) -> some View {
        NavigationStack { ThreadView(model: fixture.thread) }
            .environment(\.scenePhase, phase)
            .environment(\.threadTriage, restored ? fixture.triage : nil)
    }

    private func show(_ view: some View, in host: ImageHost) {
        host.window.rootViewController = UIHostingController(rootView: view)
        host.window.layoutIfNeeded()
    }

    private func wait(until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(condition())
    }

    /// Long enough for a mark that shouldn't come to have come.
    private func settle() async throws { try await Task.sleep(for: .milliseconds(300)) }

    @Test func openingAThreadMarksItReadInTheInbox() async throws {
        let fixture = try await fixture()
        #expect(fixture.mail.threads.first?.isUnread == true)
        let host = try ImageHost()
        defer { host.close() }

        show(view(fixture), in: host)

        try await wait { fixture.mail.threads.first?.isUnread == false }
        #expect(fixture.syncer.marks == [["m2"]])
    }

    /// A search's rows are a snapshot, so the open thread's row is cleared whether this open marked it (`false`) or
    /// another client had and a sync brought that (`true`).
    @Test(arguments: [false, true])
    func anOpenedThreadsSearchRowShowsAsRead(readElsewhere: Bool) async throws {
        let fixture = try await fixture()
        let search = fixture.mail.search
        search.text = "lunch"
        try await wait { search.results.first?.isUnread == true }
        if readElsewhere {
            try fixture.mail.store.apply(SyncBatch(messages: [
                Self.message("m2", minutes: 1, labels: [PillarStore.Label.inboxID]),
            ]))
            try await wait { fixture.thread.isRead }
        }
        let host = try ImageHost()
        defer { host.close() }

        show(view(fixture), in: host)

        try await wait { search.results.first?.isUnread == false }
        #expect(fixture.syncer.marks == (readElsewhere ? [] : [["m2"]]))
    }

    @Test func theThreadsBesideTheOpenOneInThePagerStayUnread() async throws {
        let fixture = try await fixture()
        try fixture.mail.store.apply(SyncBatch(messages: ["t0", "t2"].map { thread in
            Message(id: "m-\(thread)", threadID: thread,
                    internalDate: Date(timeIntervalSince1970: 1_797_000_000 + (thread == "t0" ? 600 : -600)),
                    labelIDs: Self.unread, snippet: "",
                    headers: MessageHeaders(subject: thread, from: EmailAddress(address: "ada@example.com")))
        }))
        try await wait { fixture.mail.threads.map(\.id) == ["t0", "t1", "t2"] }
        let host = try ImageHost()
        defer { host.close() }

        show(NavigationStack {
            ThreadPagerView(mail: fixture.mail, route: ThreadRoute(threadID: "t1"), list: { fixture.mail.threads })
        }
        .environment(\.scenePhase, .active)
        .environment(\.threadTriage, fixture.triage), in: host)

        try await wait { fixture.syncer.marks == [["m2"]] }
        try await settle()
        #expect(fixture.syncer.marks == [["m2"]])
        #expect(fixture.mail.threads.filter(\.isUnread).map(\.id) == ["t0", "t2"])
    }

    @Test func aMessageThatArrivesInTheOpenThreadIsMarkedToo() async throws {
        let fixture = try await fixture()
        let host = try ImageHost()
        defer { host.close() }
        show(view(fixture), in: host)
        try await wait { fixture.mail.threads.first?.isUnread == false }

        try fixture.mail.store.apply(SyncBatch(messages: [Self.message("m3", minutes: 2)]))

        try await wait { fixture.syncer.marks == [["m2"], ["m3"]] }
        try await wait { fixture.mail.threads.first?.isUnread == false }
    }

    /// Mail a push syncs into a thread left on screen hasn't been seen, and with no account there is no queue to use.
    /// Both are marked once that changes.
    @Test(arguments: [true, false])
    func nothingIsMarkedWhileTheAppIsAwayOrTheAccountIsBeingRestored(isAway: Bool) async throws {
        let fixture = try await fixture()
        let host = try ImageHost()
        defer { host.close() }
        show(view(fixture, phase: isAway ? .background : .active, restored: isAway), in: host)
        try await settle()
        #expect(fixture.syncer.marks.isEmpty)
        #expect(fixture.mail.threads.first?.isUnread == true)

        show(view(fixture), in: host)
        try await wait { fixture.mail.threads.first?.isUnread == false }
    }

    /// Marked unread in another client while it is open here, the message stays unread until the thread is next opened.
    @Test func aMessageMadeUnreadElsewhereStaysUnreadUntilTheNextOpen() async throws {
        let fixture = try await fixture()
        let host = try ImageHost()
        defer { host.close() }
        show(view(fixture), in: host)
        try await wait { fixture.mail.threads.first?.isUnread == false }

        // The first mark is settled, so the sync's labels stand.
        let store = fixture.mail.store
        let account = fixture.triage.accountID
        let edit = try #require(try store.pendingArchives(accountID: account).first)
        try store.markArchivesDelivered(ids: [edit.id], accountID: account)
        #expect(try store.reconcileArchive(
            id: edit.id, accountID: account, with: SyncBatch(messages: [Self.message("m2", minutes: 1)]),
            ifNothingWrittenSince: store.writeMark()))
        try await wait { fixture.mail.threads.first?.isUnread == true }
        try await settle()
        #expect(fixture.syncer.marks == [["m2"]])
        #expect(fixture.mail.threads.first?.isUnread == true)

        let reopened = fixture.mail.thread(for: ThreadRoute(threadID: "t1"))
        #expect(reopened.unreadMessageIDs == ["m2"])
    }
}
