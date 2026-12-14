import Bugger
import PillarStore
import SwiftUI

/// One thread: its messages oldest first, each with sender, recipients, date and body as plain text (FR-20).
/// Reads only the store, so a cached thread opens and reads offline (FR-34).
struct ThreadView: View {
    @State var model: ThreadModel

    /// Accessibility identifiers the UI tests find these by.
    enum ID {
        static let subject = "thread-subject"
        static func view(_ threadID: String) -> String { "thread-\(threadID)" }
        static func body(_ messageID: String) -> String { "message-body-\(messageID)" }
    }

    var body: some View {
        ScrollView {
            if model.messages.isEmpty {
                ContentUnavailableView("No Messages", systemImage: "envelope",
                                       description: Text("This conversation isn't on this iPhone."))
            } else {
                LazyVStack(alignment: .leading, spacing: 0) {
                    Text(model.subject.isEmpty ? "(no subject)" : model.subject)
                        .font(.title2.bold())
                        .padding()
                        .buggerRedacted()
                        .accessibilityIdentifier(ID.subject)
                    ForEach(model.messages) { item in
                        Divider()
                        // Black in a bug report's screenshot: sender, recipients and body are mail.
                        MessageView(item: item).padding().buggerRedacted()
                    }
                }
            }
        }
        .accessibilityIdentifier(ID.view(model.threadID))
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// One message of a thread.
struct MessageView: View {
    let item: ThreadMessage

    var body: some View {
        let message = item.message
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(message.headers.from.displayName).font(.headline)
                Spacer()
                Text(message.internalDate.formatted(date: .abbreviated, time: .shortened))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Group {
                if message.headers.from.displayName != message.headers.from.address {
                    Text(message.headers.from.address)
                }
                if !message.headers.to.isEmpty {
                    Text("To: \(MessageText.names(message.headers.to))")
                }
                if !message.headers.cc.isEmpty {
                    Text("Cc: \(MessageText.names(message.headers.cc))")
                }
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
            if let body = MessageText.body(item.bodyParts) {
                Text(body)
                    .textSelection(.enabled)
                    .padding(.top, 4)
                    .accessibilityIdentifier(ThreadView.ID.body(message.id))
            } else {
                // Only a body that was never fetched; the inbox's threads always have theirs.
                Text(MessageText.decodeEntities(message.snippet))
                    .italic()
                    .foregroundStyle(.secondary)
                    .padding(.top, 4)
                    .accessibilityIdentifier(ThreadView.ID.body(message.id))
            }
        }
    }
}
