import Foundation
import PillarAuth
import PillarService
import PillarStore
import PillarSync
import Testing
@testable import MailFeature

@MainActor
@Suite(.timeLimit(.minutes(10)))
struct TriageActionsTests {
    /// An edit of several conversations goes to the syncer once, for the account it was made for, and a search on screen drops
    /// what left.
    @Test func severalConversationsAreOneEdit() async throws {
        let store = try Cached.store()
        let syncer = BulkSyncer(store: store)
        let mail = MailModel(store: store, syncer: syncer)
        let auth = AuthModel(
            setup: .configured(google: FakeGoogleSignInClient(), service: FakeMailServiceClient()),
            secrets: InMemorySecretStore(), onSignOut: {})
        await auth.start()
        await auth.signIn()
        let accountID = try #require(auth.mailAccountID)
        let triage = ThreadTriageActions(auth: auth, mail: mail, accountID: accountID)
        mail.search.text = "ada"
        try await waitForMail("the results") { Set(mail.search.results.map(\.id)) == ["t-lunch", "t-garden"] }

        try await triage.apply(.markUnread, to: ["t-lunch", "t-garden"])
        #expect(mail.search.results.count == 2)
        try await triage.apply(.archive, to: ["t-garden"])
        #expect(mail.search.results.map(\.id) == ["t-lunch"])
        try await triage.apply(.trash, to: ["t-lunch"])
        #expect(mail.search.results.isEmpty)
        #expect(syncer.edits == [.markUnread, .archive, .trash])
        #expect(try store.pendingArchives(accountID: accountID).filter(\.addsLabel).map(\.labelID)
            == [Label.unreadID, Label.unreadID, Label.trashID])

        await #expect(throws: CancellationError.self) {
            try await ThreadTriageActions(auth: auth, mail: mail, accountID: "another").apply(.archive, to: ["t-lunch"])
        }
        #expect(syncer.edits.count == 3)
    }
}

/// A syncer that writes each edit of several conversations to the store as `SyncEngine` does, and records it.
@MainActor
private final class BulkSyncer: MailSyncing {
    private let store: MailStore
    private(set) var edits: [BulkMailboxEdit] = []

    init(store: MailStore) { self.store = store }

    func sync() async throws -> SyncEngine.Outcome { .full }
    func cancelSync() async {}
    func cancel() async {}

    func bulkEdit(threadIDs: Set<String>, accountID: String, edit: BulkMailboxEdit) async throws {
        edits.append(edit)
        _ = try store.queueBulkEdit(threadIDs: threadIDs, accountID: accountID, edit: edit)
    }
}
