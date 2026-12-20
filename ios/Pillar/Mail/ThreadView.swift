import PillarStore
import SwiftUI

/// One thread: its messages oldest first, each with sender, recipients, date and body (FR-20): HTML in a web view
/// with scripts off and remote content blocked (FR-25, FR-26), plain text as text.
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
                        .redactedMail()
                        .accessibilityIdentifier(ID.subject)
                    ForEach(model.messages) { item in
                        Divider()
                        // Black in a bug report's screenshot: sender, recipients and body are mail.
                        MessageView(item: item).padding().redactedMail()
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
            switch MessageText.body(item.bodyParts) {
            case .html(let html):
                // Scripts off and remote content blocked (FR-25, FR-26). The message's redaction covers it.
                MailWebView(html: html, accessibilityID: ThreadView.ID.body(message.id))
                    .clipShape(.rect(cornerRadius: 6))
                    .padding(.top, 4)
            case .plain(let text):
                Text(text)
                    .textSelection(.enabled)
                    .padding(.top, 4)
                    .accessibilityIdentifier(ThreadView.ID.body(message.id))
            case nil:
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
