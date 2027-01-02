import GRDB
import PillarStore
import SwiftUI

extension View {
    /// Shows, under the inbox, that Gmail refused some of the account's edits for good, with the button that tries them
    /// again (decision 0082). Nothing shows while it has refused none.
    /// - Parameter onRetry: syncs, which sends them.
    public func parkedEditsNote(mail: MailModel, accountID: String?, onRetry: @escaping () async -> Void) -> some View {
        modifier(ParkedEditsNote(mail: mail, accountID: accountID, onRetry: onRetry))
    }
}

private struct ParkedEditsNote: ViewModifier {
    let mail: MailModel
    let accountID: String?
    let onRetry: () async -> Void
    @State private var parkedArchives = 0
    @State private var archiveRetryError = false

    func body(content: Content) -> some View {
        content
            .safeAreaInset(edge: .bottom) {
                if let accountID, parkedArchives > 0 {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("Some mailbox edits couldn’t be synced", systemImage: "exclamationmark.triangle")
                        if archiveRetryError {
                            Text("Couldn’t update the mailbox edit queue.")
                        }
                        Button("Retry Mailbox Edits") {
                            do {
                                try mail.store.retryParkedArchives(accountID: accountID)
                                archiveRetryError = false
                                Task { await onRetry() }
                            } catch {
                                archiveRetryError = true
                            }
                        }
                    }
                    .font(.footnote)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
                    .background(.regularMaterial)
                }
            }
            .task(id: accountID) {
                parkedArchives = 0
                archiveRetryError = false
                guard let accountID else { return }
                do {
                    for try await count in MailStore.parkedArchiveCount(accountID: accountID).values(in: mail.store.reader) {
                        parkedArchives = count
                    }
                } catch {
                    // A later inbox appearance restarts the observation.
                }
            }
    }
}
