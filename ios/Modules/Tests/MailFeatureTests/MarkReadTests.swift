import Foundation
import PillarAuth
import PillarService
import PillarStore
import PillarSync
import Testing
@testable import MailFeature

/// Marking a thread read with no view. `ios/PillarTests/Mail/MarkReadTests.swift` has the tests that open it in one.
@MainActor
@Suite(.timeLimit(.minutes(10)))
struct MarkReadTests {
    /// A mark the store refused leaves the message unread, to be tried again.
    @Test func aFailedMarkIsTriedAgain() async throws {
        let store = try MailStore.inMemory()
        try store.apply(SyncBatch(messages: [
            Cached.message("m1", thread: "t1", minutes: 0, from: Cached.ada, subject: "Lunch"),
            Cached.message("m2", thread: "t1", minutes: 1, from: Cached.ada, subject: "Lunch",
                           labels: [Label.inboxID, Label.unreadID]),
        ]))
        let syncer = MarkingSyncer(store: store, failures: 1)
        let mail = MailModel(store: store, syncer: syncer)
        let auth = AuthModel(
            setup: .configured(google: FakeGoogleSignInClient(), service: FakeMailServiceClient()),
            secrets: InMemorySecretStore(), onSignOut: {})
        await auth.start()
        await auth.signIn()
        let triage = ThreadTriageActions(auth: auth, mail: mail, accountID: try #require(auth.mailAccountID))
        let thread = mail.thread(for: ThreadRoute(threadID: "t1"))
        let mark: (Set<String>) async throws -> Void = { try await triage.markRead("t1", messageIDs: $0) }

        await thread.markRead(thread.unreadMessageIDs, using: mark)
        #expect(thread.unreadMessageIDs == ["m2"])

        await thread.markRead(thread.unreadMessageIDs, using: mark)
        #expect(syncer.marks == [["m2"], ["m2"]])
        #expect(try store.threadRows(ids: ["t1"]).first?.isUnread == false)
        #expect(thread.unreadMessageIDs.isEmpty)
    }
}
