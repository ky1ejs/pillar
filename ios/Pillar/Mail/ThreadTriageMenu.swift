import PillarStore
import SwiftUI

/// The single-conversation actions available without swiping or selecting inbox rows.
struct ThreadTriageMenu: View {
    let actions: ThreadTriageActions
    let threadID: String
    let messages: [ThreadMessage]

    @Environment(\.dismiss) private var dismiss
    @State private var isEditing = false
    @State private var editFailed = false
    @State private var snoozeReturnTime: Date?

    var body: some View {
        Menu("More Actions", systemImage: "ellipsis.circle") {
            Button("Move to Trash", systemImage: "trash", role: .destructive) {
                edit {
                    try await actions.moveToTrash(threadID)
                    dismiss()
                }
            }
            .accessibilityIdentifier("thread-trash")

            if snoozeReturnTime == nil {
                Button("Snooze for 1 Hour", systemImage: "clock") {
                    setSnooze(Date.now.addingTimeInterval(3600))
                }
                .accessibilityIdentifier("thread-snooze")
            } else {
                Button("Cancel Snooze", systemImage: "clock.arrow.circlepath") {
                    setSnooze(nil)
                }
                .accessibilityIdentifier("thread-cancel-snooze")
            }

            if snoozeReturnTime == nil, !messages.contains(where: { $0.message.labelIDs.contains(PillarStore.Label.inboxID) }) {
                Button("Move to Inbox", systemImage: "tray") {
                    setLabel(PillarStore.Label.inboxID, add: true)
                }
            }

            if !actions.mail.userLabels.isEmpty {
                Menu("Labels", systemImage: "tag") {
                    ForEach(actions.mail.userLabels) { label in
                        let applied = messages.allSatisfy { $0.message.labelIDs.contains(label.id) }
                        let title = applied ? "Remove \(label.name)" : "Add \(label.name)"
                        Button {
                            setLabel(label.id, add: !applied)
                        } label: {
                            SwiftUI.Label(label.isManagedSnoozed ? label.name : title,
                                          systemImage: applied ? "checkmark" : "tag")
                        }
                        .disabled(label.isManagedSnoozed)
                    }
                }
                .accessibilityIdentifier("thread-labels")
            }
        }
        .accessibilityIdentifier("thread-more-actions")
        .disabled(isEditing)
        .task(id: actions.auth.mailAccountID) {
            snoozeReturnTime = nil
            guard let accountID = actions.auth.mailAccountID else { return }
            let observation = MailStore.snoozeReturnTime(threadID: threadID, accountID: accountID)
            do {
                for try await returnAt in observation.values(in: actions.mail.store.reader) {
                    snoozeReturnTime = returnAt
                }
            } catch {}
        }
        .alert("Conversation Couldn't Be Updated", isPresented: $editFailed) {
            Button("OK", role: .cancel) {}
        }
    }

    private func setSnooze(_ returnAt: Date?) {
        edit {
            guard let accountID = actions.auth.mailAccountID else { throw CancellationError() }
            try await actions.mail.syncer.setSnooze(threadID: threadID, accountID: accountID, returnAt: returnAt)
            await actions.mail.search.refreshInboxResults()
        }
    }

    private func setLabel(_ labelID: String, add: Bool) {
        edit {
            guard let accountID = actions.auth.mailAccountID else { throw CancellationError() }
            try await actions.mail.syncer.setLabel(threadID: threadID, accountID: accountID, labelID: labelID, add: add)
            if labelID == PillarStore.Label.inboxID {
                await actions.mail.search.refreshInboxResults()
            }
        }
    }

    private func edit(_ action: @escaping @MainActor () async throws -> Void) {
        isEditing = true
        Task {
            defer { isEditing = false }
            do {
                try await action()
            } catch {
                editFailed = true
            }
        }
    }
}
