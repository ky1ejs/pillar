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

    /// Decision 0164: a message the user has had in front of them, read, isn't marked read again when it is made unread, until
    /// the thread next opens. One nobody has seen is.
    @Test func aSeenMessageMadeUnreadIsLeftUnreadUntilTheNextOpen() async throws {
        let store = try MailStore.inMemory()
        func apply(_ labels: Set<String>, to ids: [String]) throws {
            try store.apply(SyncBatch(messages: ids.map {
                Cached.message($0, thread: "t1", minutes: 0, from: Cached.ada, subject: "Lunch", labels: labels)
            }))
        }
        try apply([Label.inboxID], to: ["m1", "m2"])
        let mail = MailModel(store: store, syncer: ScriptedSyncer())
        let (seen, beside) = (mail.thread(for: ThreadRoute(threadID: "t1")), mail.thread(for: ThreadRoute(threadID: "t1")))
        #expect(seen.readMessageIDs == ["m1", "m2"])
        seen.leaveUnread(ifMadeUnreadAgain: seen.readMessageIDs)

        try apply([Label.inboxID, Label.unreadID], to: ["m1", "m2", "m3"])

        try await waitForMail("the new labels") { seen.messages.count == 3 && beside.messages.count == 3 }
        #expect(seen.readMessageIDs.isEmpty)
        #expect(seen.unreadMessageIDs == ["m3"])
        #expect(beside.unreadMessageIDs == ["m1", "m2", "m3"])
        #expect(mail.thread(for: ThreadRoute(threadID: "t1")).unreadMessageIDs == ["m1", "m2", "m3"])
    }
}
