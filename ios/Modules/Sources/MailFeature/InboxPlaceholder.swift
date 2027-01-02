import SwiftUI

/// Accessibility identifiers the UI tests find these views by.
enum InboxStateID {
    static let firstSync = "inbox-first-sync"
    static let empty = "inbox-empty"
    static let failed = "inbox-failed"
    static let retry = "inbox-retry"
    static let grantAccess = "inbox-grant-access"
    static let syncError = "inbox-sync-error"
}

/// What shows in place of the inbox's rows when there are none. Never shown over cached threads.
public struct InboxPlaceholder: View {
    let mail: MailModel
    let onGrantAccess: (() async -> Void)?
    let onRetry: () async -> Void

    /// - Parameters:
    ///   - onGrantAccess: asks Google again for access to Gmail, then syncs; nil offers no button for it.
    ///   - onRetry: what Try Again does; nil only syncs.
    public init(mail: MailModel, onGrantAccess: (() async -> Void)?, onRetry: (() async -> Void)? = nil) {
        self.mail = mail
        self.onGrantAccess = onGrantAccess
        self.onRetry = onRetry ?? { await mail.refresh() }
    }

    public var body: some View {
        switch mail.content {
        case .threads:
            EmptyView()
        case .firstSync:
            ProgressView("Getting your mail…")
                .accessibilityIdentifier(InboxStateID.firstSync)
        case .empty:
            ContentUnavailableView("No Mail", systemImage: "tray", description: Text("The inbox is empty."))
                .accessibilityIdentifier(InboxStateID.empty)
        case .failed(let message):
            ContentUnavailableView {
                Label(mail.failureTitle, systemImage: mail.needsGmailAccess ? "lock" : "wifi.exclamationmark")
                    .accessibilityIdentifier(InboxStateID.failed)
            } description: {
                Text(message)
            } actions: {
                #if os(macOS)
                // A Mac puts them side by side, which is wider than the inbox's column.
                VStack { actions }
                #else
                actions
                #endif
            }
            #if os(macOS)
            .padding(.horizontal, 12)
            #endif
        }
    }

    @ViewBuilder private var actions: some View {
        if mail.offersGmailAccess, let onGrantAccess {
            GrantAccessButton(action: onGrantAccess).buttonStyle(.borderedProminent)
        }
        Button("Try Again") { Task { await onRetry() } }
            .accessibilityIdentifier(InboxStateID.retry)
    }
}

/// Why the last sync failed, in a row above the inbox's own.
public struct InboxSyncNote: View {
    let note: String
    let offersGmailAccess: Bool
    let onGrantAccess: (() async -> Void)?
    let onRetry: (() async -> Void)?

    /// - Parameters:
    ///   - note: `MailModel.syncNote`.
    ///   - offersGmailAccess: `MailModel.offersGmailAccess`.
    ///   - onGrantAccess: as `InboxPlaceholder`'s.
    ///   - onRetry: syncs again; nil offers no "Try Again", as on the iPhone, whose inbox pulls to refresh.
    public init(
        note: String, offersGmailAccess: Bool, onGrantAccess: (() async -> Void)?, onRetry: (() async -> Void)? = nil
    ) {
        self.note = note
        self.offersGmailAccess = offersGmailAccess
        self.onGrantAccess = onGrantAccess
        self.onRetry = onRetry
    }

    public var body: some View {
        Label(note, systemImage: "exclamationmark.triangle")
            .font(.footnote)
            .foregroundStyle(.secondary)
            .accessibilityIdentifier(InboxStateID.syncError)
        // Over cached mail the note stands in for the placeholder, so it carries the placeholder's action.
        if offersGmailAccess, let onGrantAccess { GrantAccessButton(action: onGrantAccess) }
        if let onRetry {
            Button("Try Again") { Task { await onRetry() } }
                .accessibilityIdentifier(InboxStateID.retry)
        }
    }
}

private struct GrantAccessButton: View {
    let action: () async -> Void

    var body: some View {
        Button("Give Pillar Access to Gmail") { Task { await action() } }
            .accessibilityIdentifier(InboxStateID.grantAccess)
    }
}

/// What the outbox says over the mail: queued, awaiting confirmation or refused (`MailModel.outgoingNotes`). Nothing
/// while the outbox has none.
public struct OutgoingMailNotes: View {
    let mail: MailModel

    public init(mail: MailModel) {
        self.mail = mail
    }

    public var body: some View {
        if !mail.outgoingNotes.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(mail.outgoingNotes, id: \.self) { note in
                    Label(note, systemImage: "tray")
                }
            }
            .font(.footnote)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.bar)
            .accessibilityIdentifier("outgoing-mail-status")
        }
    }
}
