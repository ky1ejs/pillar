import PillarAuth
import PillarStore
import SwiftUI

/// What the views do to a conversation, for the account that was signed in when they were made. Each one throws
/// `CancellationError` once another account is signed in, or none.
public struct ThreadTriageActions: Equatable, Sendable {
    public let auth: AuthModel
    public let mail: MailModel
    public let accountID: String

    public init(auth: AuthModel, mail: MailModel, accountID: String) {
        self.auth = auth
        self.mail = mail
        self.accountID = accountID
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.auth === rhs.auth && lhs.mail === rhs.mail && lhs.accountID == rhs.accountID
    }

    @MainActor public func archive(_ threadID: String) async throws {
        guard auth.mailAccountID == accountID else { throw CancellationError() }
        try await mail.syncer.archive(threadID: threadID, accountID: accountID)
        await mail.search.refreshInboxResults()
    }

    @MainActor public func setSnooze(_ threadID: String, returnAt: Date?) async throws {
        guard auth.mailAccountID == accountID else { throw CancellationError() }
        try await mail.syncer.setSnooze(threadID: threadID, accountID: accountID, returnAt: returnAt)
        await mail.search.refreshInboxResults()
    }

    @MainActor public func moveToTrash(_ threadID: String, visibleMessageIDs: Set<String>? = nil) async throws {
        guard auth.mailAccountID == accountID else { throw CancellationError() }
        try await mail.syncer.trash(threadID: threadID, accountID: accountID, visibleMessageIDs: visibleMessageIDs)
        await mail.search.refreshAfterTrash(threadID: threadID)
    }

    @MainActor public func markRead(_ threadID: String, messageIDs: Set<String>) async throws {
        guard auth.mailAccountID == accountID else { throw CancellationError() }
        try await mail.syncer.markRead(threadID: threadID, accountID: accountID, messageIDs: messageIDs)
    }

    /// Does `edit` to every one of `threadIDs` as one change in the queue (decision 0086).
    @MainActor public func apply(_ edit: BulkMailboxEdit, to threadIDs: Set<String>) async throws {
        guard auth.mailAccountID == accountID else { throw CancellationError() }
        try await mail.syncer.bulkEdit(threadIDs: threadIDs, accountID: accountID, edit: edit)
        switch edit {
        case .archive: await mail.search.refreshInboxResults()
        case .trash: await mail.search.refreshAfterTrash(threadIDs: threadIDs)
        case .markRead, .markUnread, .label: break
        }
    }
}

extension EnvironmentValues {
    @Entry public var threadTriage: ThreadTriageActions?
}
