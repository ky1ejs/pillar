import PillarStore
import SwiftUI

/// The single-conversation actions available without swiping or selecting inbox rows.
struct ThreadTriageMenu: View {
    let actions: ThreadArchiveAction
    let threadID: String
    let messages: [ThreadMessage]

    @Environment(\.dismiss) private var dismiss
    @State private var labels: [PillarStore.Label] = []
    @State private var isEditing = false
    @State private var editFailed = false

    var body: some View {
        Menu("More Actions", systemImage: "ellipsis.circle") {
            Button("Move to Trash", systemImage: "trash", role: .destructive) {
                edit {
                    guard let accountID = actions.auth.mailAccountID else { throw CancellationError() }
                    try await actions.mail.syncer.trash(threadID: threadID, accountID: accountID)
                    await actions.mail.search.refreshAfterTrash(threadID: threadID)
                    dismiss()
                }
            }
            .accessibilityIdentifier("thread-trash")

            if !messages.contains(where: { $0.message.labelIDs.contains(PillarStore.Label.inboxID) }) {
                Button("Move to Inbox", systemImage: "tray") {
                    setLabel(PillarStore.Label.inboxID, add: true)
                }
            }

            if !labels.isEmpty {
                Menu("Labels", systemImage: "tag") {
                    ForEach(labels) { label in
                        let applied = messages.allSatisfy { $0.message.labelIDs.contains(label.id) }
                        Button {
                            setLabel(label.id, add: !applied)
                        } label: {
                            SwiftUI.Label(label.name, systemImage: applied ? "checkmark" : "tag")
                        }
                    }
                }
                .accessibilityIdentifier("thread-labels")
            }
        }
        .accessibilityIdentifier("thread-more-actions")
        .disabled(isEditing)
        .task { labels = (try? actions.mail.store.userLabels()) ?? [] }
        .alert("Conversation Couldn't Be Updated", isPresented: $editFailed) {
            Button("OK", role: .cancel) {}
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
