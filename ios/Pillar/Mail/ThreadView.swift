import ComposeFeature
import MailFeature
import MailWeb
import PillarAvatars
import PillarStore
import PillarSync
import PillarUI
import SwiftUI

/// One thread: its messages oldest first, each with sender, recipients, date and body (FR-20): HTML in a web view
/// with scripts off and remote content blocked (FR-25, FR-26) and its inline images shown from the attachment cache
/// (FR-27), plain text as text, and its attachments under it, each opened in Quick Look on a tap (FR-27). Each
/// message offers Reply, Reply All and Forward, which open the compose sheet filled in (FR-22, FR-24).
/// Reads only the store, so a cached thread opens and reads offline (FR-34); an attachment's bytes are fetched only
/// when its row is tapped. Opened from search, a thread out of the inbox is first fetched from Gmail when it can
/// be (`ThreadModel.fetchIfOutOfInbox()`, decision 0070).
struct ThreadView: View {
    @State var model: ThreadModel
    /// Whether this is the thread on screen, of those `ThreadPagerView` holds. Only it has the bottom bar, is fetched
    /// and is marked read.
    var isCurrent = true
    /// Opens the compose sheet on a Reply, Reply All or Forward of a message (`MainView`). Nil hides the actions.
    var remoteImageCache: RemoteImageCache?
    var onReply: ((Draft.Kind, ThreadMessage) -> Void)?
    /// Called once the thread is archived or trashed.
    var onLeave: () -> Void = {}
    /// True only while an attachment's preview fully covers the thread, as `MainView` does for Settings, so the
    /// thread's marks don't paint over the preview. The preview is mail too, so it carries its own mark.
    @State private var previewCoversMail = false
    @State private var snoozePicker: SnoozePickerRequest?
    @State private var snoozePickerCoversMail = false
    @Environment(\.threadTriage) private var triage
    @Environment(\.mailtoArrivals) private var mailtoArrivals
    @State private var triaging = false
    @State private var archiveFailed = false
    @State private var trashFailed = false
    @AppStorage(ThreadActionsSide.key) private var actionsSide = ThreadActionsSide.right
    @Environment(\.mailIsCovered) private var coveredFromAbove
    @Environment(\.scenePhase) private var scenePhase

    /// The messages open in front of the user that Gmail verified: none while the app isn't in use, when a push can
    /// sync mail nobody has seen into the thread left on screen.
    private var openedMessageIDs: [String] { isCurrent && scenePhase == .active ? model.verifiedMessageIDs : [] }

    /// The unread messages open in front of the user: none while the app isn't in use, as above, or while the account
    /// that would mark them read is still being restored.
    private var unreadOnScreen: Set<String> {
        isCurrent && scenePhase == .active && triage != nil ? model.unreadMessageIDs : []
    }

    /// Whether the thread is open in front of the user with nothing in it unread, just marked or read elsewhere.
    private var isReadOnScreen: Bool { isCurrent && scenePhase == .active && model.isRead }

    /// Accessibility identifiers the UI tests find these by.
    enum ID {
        static let subject = "thread-subject"
        static let fetching = "thread-fetching"
        static let fetchFailed = "thread-fetch-failed"
        static let retry = "thread-retry"
        static func view(_ threadID: String) -> String { "thread-\(threadID)" }
        static func body(_ messageID: String) -> String { "message-body-\(messageID)" }
        static func reply(_ messageID: String) -> String { "message-reply-\(messageID)" }
        static func replyAll(_ messageID: String) -> String { "message-reply-all-\(messageID)" }
        static func forward(_ messageID: String) -> String { "message-forward-\(messageID)" }
    }

    var body: some View {
        ScrollView {
            if model.messages.isEmpty {
                switch model.fetchState {
                case .fetching:
                    ProgressView("Getting this conversation from Gmail…")
                        .padding(.top, 80)
                        .accessibilityIdentifier(ID.fetching)
                case .failed(let message):
                    ContentUnavailableView {
                        Label("Conversation Couldn't Load", systemImage: "wifi.exclamationmark")
                    } description: {
                        Text(message)
                    } actions: {
                        Button("Try Again") { Task { await model.retry() } }
                            .accessibilityIdentifier(ID.retry)
                    }
                    .accessibilityIdentifier(ID.fetchFailed)
                case .idle:
                    ContentUnavailableView("No Messages", systemImage: "envelope",
                                           description: Text("This conversation isn't on this iPhone."))
                }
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
                        MessageView(item: item, attachments: model.attachments, opener: model.opener, remoteImageCache: remoteImageCache, onReply: onReply)
                            .padding(.vertical)
                            .redactedMail()
                    }
                }
            }
        }
        .environment(\.mailIsCovered, coveredFromAbove || previewCoversMail || snoozePickerCoversMail)
        .accessibilityIdentifier(ID.view(model.threadID))
        .navigationBarTitleDisplayMode(.inline)
        // Within the thumb's reach.
        .toolbar {
            if isCurrent, let triage, !model.messages.isEmpty {
                switch actionsSide {
                case .left:
                    archiveAndTrash(triage)
                    ToolbarSpacer(.flexible, placement: .bottomBar)
                    moreActions(triage)
                case .right:
                    moreActions(triage)
                    ToolbarSpacer(.flexible, placement: .bottomBar)
                    archiveAndTrash(triage)
                }
            }
        }
        .alert("Conversation Couldn't Be Archived", isPresented: $archiveFailed) {
            Button("OK", role: .cancel) {}
        }
        .alert("Conversation Couldn't Be Moved to Trash", isPresented: $trashFailed) {
            Button("OK", role: .cancel) {}
        }
        // Opened from search, a thread out of the inbox is fetched from Gmail as it opens (decision 0070).
        .task(id: isCurrent) {
            guard isCurrent else { return }
            await model.fetchIfOutOfInbox()
            await model.fetchMissingVerdicts()
        }
        // An open is what puts a company's domain on the list of opened ones (decision 0099), and nothing else is. It
        // runs again when a message or its verdict arrives while the thread is up.
        .task(id: openedMessageIDs) { await model.recordOpenedDomains(of: openedMessageIDs) }
        // Opening a thread marks it read, and so does each message that arrives while it is up (decision 0164). In a
        // task of its own, so leaving the thread at once doesn't cancel it.
        .onChange(of: unreadOnScreen, initial: true) { _, unread in
            guard let triage, !unread.isEmpty else { return }
            Task { await model.markRead(unread) { try await triage.markRead(model.threadID, messageIDs: $0) } }
        }
        // A search's rows are as they were when it ran, so one can still show as unread a thread read since.
        .onChange(of: isReadOnScreen, initial: true) { _, isRead in
            if isRead { triage?.mail.search.markRead(threadID: model.threadID) }
        }
        .sheet(item: $snoozePicker, onDismiss: { snoozePickerCoversMail = false }) { request in
            SnoozeTimePicker(returnAt: request.returnAt) { returnAt in
                guard let triage else { throw CancellationError() }
                try await triage.setSnooze(model.threadID, returnAt: returnAt)
            }
            .onSheetCovering { snoozePickerCoversMail = $0 }
        }
        .sheet(item: Bindable(model.opener).preview) { preview in
            // Black in a bug report's screenshot: the attachment is mail. The sheet sees the thread's own
            // `mailIsCovered`, not `previewCoversMail`, so this mark stays on while the preview is up. The mark comes
            // before `ignoresSafeArea()`: after it, the mark would end at the safe area and the page would show below.
            QuickLookPreview(url: preview.url) { model.opener.preview = nil }
                .redactedMail()
                .ignoresSafeArea()
                .onSheetCovering { previewCoversMail = $0 }
        }
        .onChange(of: mailtoArrivals) {
            snoozePicker = nil
            model.opener.preview = nil
        }
        .onChange(of: model.opener.preview) { if model.opener.preview == nil { previewCoversMail = false } }
    }

    @ToolbarContentBuilder private func archiveAndTrash(_ triage: ThreadTriageActions) -> some ToolbarContent {
        if model.messages.contains(where: { $0.message.labelIDs.contains(PillarStore.Label.inboxID) }) {
            ToolbarItem(placement: .bottomBar) {
                Button("Archive", systemImage: "archivebox") {
                    leave(onFailure: $archiveFailed) { try await triage.archive(model.threadID) }
                }
                .disabled(triaging)
                .accessibilityIdentifier("thread-archive")
            }
        }
        ToolbarItem(placement: .bottomBar) {
            Button("Move to Trash", systemImage: "trash", role: .destructive) {
                leave(onFailure: $trashFailed) { try await triage.moveToTrash(model.threadID) }
            }
            .disabled(triaging)
            .accessibilityIdentifier("thread-trash")
        }
    }

    private func moreActions(_ triage: ThreadTriageActions) -> some ToolbarContent {
        ToolbarItem(placement: .bottomBar) {
            ThreadTriageMenu(actions: triage, threadID: model.threadID, messages: model.messages) {
                snoozePicker = SnoozePickerRequest(returnAt: $0)
            }
        }
    }

    /// Takes the thread out of the list and moves on, or raises `failed`.
    private func leave(onFailure failed: Binding<Bool>, _ edit: @escaping @MainActor () async throws -> Void) {
        triaging = true
        Task {
            defer { triaging = false }
            do {
                try await edit()
                onLeave()
            } catch {
                failed.wrappedValue = true
            }
        }
    }
}

/// A message's header: its sender's name, date, address and To and Cc lines, with the sender's avatar at the leading
/// edge, beside them.
struct MessageHeader: View {
    let message: Message

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            AvatarView(sender: message.headers.from, verdict: message.dmarcVerdict)
                .frame(width: AvatarView.size, height: AvatarView.size)
            lines
        }
    }

    /// The header's text, beside the avatar.
    var lines: some View {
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
        }
    }
}

/// A mail's body as plain text, selectable, with its web links tappable. A view of its own, so the links are looked
/// for again only when the text changes, not each time the thread is drawn. A long text shows at once and gets its
/// links when they are found, off the main thread: 1 MB takes about a second.
struct PlainMailText: View {
    let text: String
    /// The long text last looked through, and it with its links.
    @State private var found: (text: String, linked: AttributedString)?

    /// The longest text, in UTF-8 bytes, whose links are looked for as it is drawn.
    private static let short = 10_000

    var body: some View {
        Text(shown)
            .textSelection(.enabled)
            .task(id: text) {
                guard text.utf8.count > Self.short, found?.text != text else { return }
                let text = text
                let linked = await Task.detached { MessageText.linked(text) }.value
                if !Task.isCancelled { found = (text, linked) }
            }
    }

    private var shown: AttributedString {
        if text.utf8.count <= Self.short { return MessageText.linked(text) }
        if let found, found.text == text { return found.linked }
        return AttributedString(text)
    }
}

/// One message of a thread.
struct MessageView: View {
    let item: ThreadMessage
    /// Where the message's inline images come from.
    let attachments: any AttachmentCaching
    /// Opens the message's attachments.
    let opener: AttachmentOpener
    /// Opens a Reply, Reply All or Forward of the message; nil shows no actions.
    var remoteImageCache: RemoteImageCache?
    var onReply: ((Draft.Kind, ThreadMessage) -> Void)?

    var body: some View {
        let message = item.message
        VStack(alignment: .leading, spacing: 6) {
            MessageHeader(message: message)
                .padding(.horizontal)
            let content = MessageContent(item)
            switch content.body {
            case .html(let html):
                // Scripts off and remote content blocked (FR-25, FR-26). The message's redaction covers it.
                // Its inline images come from the cache, fetched once if they aren't on disk (FR-27).
                MailWebView(
                    html: html, accessibilityID: ThreadView.ID.body(message.id),
                    images: MailImages(messageID: message.id, parts: item.bodyParts, cache: attachments),
                    remoteImageCache: remoteImageCache
                ) {
                    footer(content)
                        .padding(.horizontal)
                }
            case .plain(let text):
                PlainMailText(text: text)
                    .padding(.top, 4)
                    .padding(.horizontal)
                    .accessibilityIdentifier(ThreadView.ID.body(message.id))
                footer(content)
                    .padding(.horizontal)
            case nil:
                // A body that was never fetched, or a mail with no text part. With attachments, the list is the
                // body; with none, the placeholder says so, so the space is never blank (FR-27).
                if let placeholder = content.placeholder {
                    Text(placeholder)
                        .italic()
                        .foregroundStyle(.secondary)
                        .padding(.top, 4)
                        .padding(.horizontal)
                        .accessibilityIdentifier(ThreadView.ID.body(message.id))
                }
                footer(content)
                    .padding(.horizontal)
            }
        }
    }

    @ViewBuilder private func footer(_ content: MessageContent) -> some View {
        AttachmentListView(rows: content.attachments, opener: opener)
        if let onReply { actions(onReply) }
    }

    /// Reply, Reply All and Forward, side by side, or one above another when the text is too large for a row.
    private func actions(_ onReply: @escaping (Draft.Kind, ThreadMessage) -> Void) -> some View {
        let buttons = Group {
            Button("Reply", systemImage: "arrowshape.turn.up.left") { onReply(.reply, item) }
                .accessibilityIdentifier(ThreadView.ID.reply(item.id))
            Button("Reply All", systemImage: "arrowshape.turn.up.left.2") { onReply(.replyAll, item) }
                .accessibilityIdentifier(ThreadView.ID.replyAll(item.id))
            Button("Forward", systemImage: "arrowshape.turn.up.right") { onReply(.forward, item) }
                .accessibilityIdentifier(ThreadView.ID.forward(item.id))
        }
        .buttonStyle(.bordered)
        .font(.subheadline)
        return ViewThatFits(in: .horizontal) {
            HStack { buttons }
            VStack(alignment: .leading) { buttons }
        }
        .padding(.top, 8)
    }
}
