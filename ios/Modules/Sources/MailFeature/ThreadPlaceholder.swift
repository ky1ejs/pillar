import SwiftUI

/// What a thread shows in place of its messages when the store has none: that it is being fetched from Gmail, why it
/// couldn't be, or that it isn't on this device.
public struct ThreadPlaceholder: View {
    let model: ThreadModel

    /// Accessibility identifiers the UI tests find these by.
    enum ID {
        static let fetching = "thread-fetching"
        static let fetchFailed = "thread-fetch-failed"
        static let retry = "thread-retry"
    }

    public init(model: ThreadModel) {
        self.model = model
    }

    public var body: some View {
        switch model.fetchState {
        case .fetching:
            ProgressView("Getting this conversation from Gmail…")
                .padding(.top, 80)
                .accessibilityIdentifier(ID.fetching)
        case .failed(let message):
            ContentUnavailableView {
                Label("Conversation Couldn't Load", systemImage: "wifi.exclamationmark")
                    .accessibilityIdentifier(ID.fetchFailed)
            } description: {
                Text(message)
            } actions: {
                Button("Try Again") { Task { await model.retry() } }
                    .accessibilityIdentifier(ID.retry)
            }
        case .idle:
            ContentUnavailableView("No Messages", systemImage: "envelope",
                                   description: Text("This conversation isn't on \(MailModel.thisDevice)."))
        }
    }
}
