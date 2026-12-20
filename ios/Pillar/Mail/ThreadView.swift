import PillarStore
import PillarSync
import SwiftUI

/// One thread: its messages oldest first, each with sender, recipients, date and body (FR-20): HTML in a web view
/// with scripts off and remote content blocked (FR-25, FR-26) and its inline images shown from the attachment cache
/// (FR-27), plain text as text, and its attachments under it, each opened in Quick Look on a tap (FR-27).
/// Reads only the store, so a cached thread opens and reads offline (FR-34); an attachment's bytes are fetched only
/// when its row is tapped.
struct ThreadView: View {
    @State var model: ThreadModel
    /// True only while an attachment's preview fully covers the thread, as `MainView` does for Settings, so the
    /// thread's marks don't paint over the preview. The preview is mail too, so it carries its own mark.
    @State private var previewCoversMail = false
    @Environment(\.mailIsCovered) private var coveredFromAbove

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
                        MessageView(item: item, attachments: model.attachments, opener: model.opener)
                            .padding()
                            .redactedMail()
                    }
                }
            }
        }
        .environment(\.mailIsCovered, coveredFromAbove || previewCoversMail)
        .accessibilityIdentifier(ID.view(model.threadID))
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: Bindable(model.opener).preview) { preview in
            // Black in a bug report's screenshot: the attachment is mail. The sheet sees the thread's own
            // `mailIsCovered`, not `previewCoversMail`, so this mark stays on while the preview is up.
            QuickLookPreview(url: preview.url) { model.opener.preview = nil }
                .ignoresSafeArea()
                .redactedMail()
                .onSheetCovering { previewCoversMail = $0 }
        }
        .onChange(of: model.opener.preview) { if model.opener.preview == nil { previewCoversMail = false } }
    }
}

/// One message of a thread.
struct MessageView: View {
    let item: ThreadMessage
    /// Where the message's inline images come from.
    let attachments: any AttachmentCaching
    /// Opens the message's attachments.
    let opener: AttachmentOpener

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
            let content = MessageContent(item)
            switch content.body {
            case .html(let html):
                // Scripts off and remote content blocked (FR-25, FR-26). The message's redaction covers it.
                // Its inline images come from the cache, fetched once if they aren't on disk (FR-27).
                MailWebView(
                    html: html, accessibilityID: ThreadView.ID.body(message.id),
                    images: MailImages(messageID: message.id, parts: item.bodyParts, cache: attachments))
                    .clipShape(.rect(cornerRadius: 6))
                    .padding(.top, 4)
            case .plain(let text):
                Text(text)
                    .textSelection(.enabled)
                    .padding(.top, 4)
                    .accessibilityIdentifier(ThreadView.ID.body(message.id))
            case nil:
                // A body that was never fetched, or a mail with no text part. With attachments, the list is the
                // body; with none, the placeholder says so, so the space is never blank (FR-27).
                if let placeholder = content.placeholder {
                    Text(placeholder)
                        .italic()
                        .foregroundStyle(.secondary)
                        .padding(.top, 4)
                        .accessibilityIdentifier(ThreadView.ID.body(message.id))
                }
            }
            AttachmentListView(rows: content.attachments, opener: opener)
        }
    }
}
