import PillarStore
import SwiftUI

/// The single-conversation actions available without swiping or selecting inbox rows.
public struct ThreadTriageMenu: View {
    let actions: ThreadTriageActions
    let threadID: String
    let messages: [ThreadMessage]
    let chooseSnoozeTime: (Date?) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var isEditing = false
    @State private var editFailed = false
    @State private var snoozeReturnTime: Date?

    /// `chooseSnoozeTime` asks for a time to return, starting from the one it is snoozed until now, if any.
    public init(
        actions: ThreadTriageActions, threadID: String, messages: [ThreadMessage],
        chooseSnoozeTime: @escaping (Date?) -> Void
    ) {
        self.actions = actions
        self.threadID = threadID
        self.messages = messages
        self.chooseSnoozeTime = chooseSnoozeTime
    }

    public var body: some View {
        Menu("More Actions", systemImage: "ellipsis.circle") {
            Button("Move to Trash", systemImage: "trash", role: .destructive) {
                edit {
                    try await actions.moveToTrash(threadID)
                    dismiss()
                }
            }
            .accessibilityIdentifier("thread-trash")

            Button(snoozeReturnTime == nil ? "Snooze…" : "Change Snooze Time…", systemImage: "clock") {
                chooseSnoozeTime(snoozeReturnTime)
            }
            .accessibilityIdentifier("thread-snooze")

            if snoozeReturnTime != nil {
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
            try await actions.setSnooze(threadID, returnAt: returnAt)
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
