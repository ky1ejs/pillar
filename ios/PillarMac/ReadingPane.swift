import MailFeature
import MailWeb
import PillarAuth
import PillarStore
import PillarSync
import PillarUI
import QuickLook
import QuickLookUI
import SwiftUI

/// The window's last column: the conversation selected in the list, or why there is none to show.
struct ReadingPane: View {
    let pane: ReadingPaneModel
    let auth: AuthModel
    let mail: MailModel
    /// What the list has selected, of the conversations it shows.
    let selection: Set<InboxThread.ID>
    /// Opens a link in a mail, always http or https.
    var openLink: @MainActor (URL) -> Void = { NSWorkspace.shared.open($0) }

    var body: some View {
        // The stack keeps the column's width when there is nothing in it.
        ZStack {
            if selection.isEmpty {
                ContentUnavailableView("No Conversation Selected", systemImage: "envelope")
            } else if selection.count > 1 {
                ContentUnavailableView("\(selection.count) Conversations Selected", systemImage: "envelope")
            } else if let thread = pane.thread {
                ThreadPane(
                    thread: thread, pane: pane,
                    triage: auth.mailAccountID.map { ThreadTriageActions(auth: auth, mail: mail, accountID: $0) },
                    remoteImageCache: mail.remoteImageCache, openLink: openLink)
                    // Each conversation has views of its own: a mail's loads what it was made with.
                    .id(ObjectIdentifier(thread))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: selection) { await pane.follow(selection) }
    }
}

/// One conversation: its messages oldest first, each with its sender, recipients, date, body and attachments, by the
/// iPhone's rules (`ThreadView`).
private struct ThreadPane: View {
    let thread: ThreadModel
    let pane: ReadingPaneModel
    let triage: ThreadTriageActions?
    let remoteImageCache: RemoteImageCache?
    let openLink: @MainActor (URL) -> Void
    /// Whether the window is the one in front. With another in front, or another app, a sync can bring mail nobody has seen
    /// into the conversation left open. The window's `scenePhase` stays active throughout.
    @Environment(\.appearsActive) private var isInFront

    /// The unread messages in front of the user: none while there is no account to mark them read for.
    private var unreadOnScreen: Set<String> { isInFront && triage != nil ? thread.unreadMessageIDs : [] }
    private var readOnScreen: Set<String> { isInFront ? thread.readMessageIDs : [] }

    var body: some View {
        ScrollView {
            if thread.messages.isEmpty {
                ThreadPlaceholder(model: thread)
                    .frame(maxWidth: .infinity)
            } else {
                LazyVStack(alignment: .leading, spacing: 0) {
                    Text(thread.subject.isEmpty ? "(no subject)" : thread.subject)
                        .font(.title2.bold())
                        .padding()
                        .redactedMail()
                    ForEach(thread.messages) { item in
                        Divider()
                        MessagePane(item: item, thread: thread, remoteImageCache: remoteImageCache, openLink: openLink)
                            .padding(.vertical)
                            .redactedMail()
                    }
                }
            }
        }
        .scrollPosition(Bindable(pane).position)
        .onScrollGeometryChange(for: ScrollGeometry.self) { $0 } action: { pane.geometry = $1 }
        .onKeyPress(phases: [.down, .repeat]) { pane.scroll($0, all: true) }
        // A link in a plain text mail. `MailWebView` hands over an HTML mail's.
        .environment(\.openURL, OpenURLAction { openLink($0); return .handled })
        .quickLookPreview(Binding { thread.opener.preview?.url } set: { if $0 == nil { thread.opener.preview = nil } })
        // No attachment stays up once its conversation is closed, as by a sign-out.
        .onDisappear { if QLPreviewPanel.sharedPreviewPanelExists() { QLPreviewPanel.shared().orderOut(nil) } }
        .task { await thread.fetchIfOutOfInbox() }
        // Opening a conversation marks it read, and so does each message that arrives while it is in front (decision 0164).
        // In a task of its own, so leaving it at once doesn't cancel it.
        .onChange(of: unreadOnScreen, initial: true) { _, unread in
            guard let triage, !unread.isEmpty else { return }
            Task { await thread.markRead(unread) { try await triage.markRead(thread.threadID, messageIDs: $0) } }
        }
        .onChange(of: readOnScreen, initial: true) { _, read in thread.leaveUnread(ifMadeUnreadAgain: read) }
    }
}

/// One message of the conversation.
private struct MessagePane: View {
    let item: ThreadMessage
    let thread: ThreadModel
    let remoteImageCache: RemoteImageCache?
    let openLink: @MainActor (URL) -> Void

    var body: some View {
        let content = MessageContent(item)
        let bodyID = "message-body-\(item.id)"
        let attachments = AttachmentList(rows: content.attachments, opener: thread.opener).padding(.horizontal)
        VStack(alignment: .leading, spacing: 6) {
            MessageHeader(message: item.message)
                .padding(.horizontal)
            switch content.body {
            case .html(let html):
                MailWebView(
                    html: html, accessibilityID: bodyID,
                    images: MailImages(messageID: item.id, parts: item.bodyParts, cache: thread.attachments),
                    remoteImageCache: remoteImageCache, open: openLink
                ) { attachments }
            case .plain(let text):
                PlainMailText(text: text)
                    .padding(.top, 4)
                    .padding(.horizontal)
                    .accessibilityIdentifier(bodyID)
                attachments
            case nil:
                if let placeholder = content.placeholder {
                    Text(placeholder)
                        .italic()
                        .foregroundStyle(.secondary)
                        .padding(.top, 4)
                        .padding(.horizontal)
                        .accessibilityIdentifier(bodyID)
                }
                attachments
            }
        }
    }
}

/// A message's attachments under its body. A click on one opens it in Quick Look, and the button beside it saves it.
private struct AttachmentList: View {
    let rows: [AttachmentRow]
    let opener: AttachmentOpener

    var body: some View {
        if !rows.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(rows) { row in
                    HStack {
                        Button {
                            Task { await opener.open(row) }
                        } label: {
                            AttachmentLabel(row: row, state: opener.state(of: row))
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("attachment-\(row.messageID)-\(row.partID)")
                        Button("Save “\(row.filename)”…", systemImage: "square.and.arrow.down") {
                            Task { await opener.save(row, askWhere: AttachmentSavePanel.ask) }
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .help("Save…")
                        .accessibilityIdentifier("attachment-save-\(row.messageID)-\(row.partID)")
                    }
                    .frame(maxWidth: 440)
                }
            }
            .padding(.top, 8)
        }
    }
}

/// Asks where to save an attachment. The sandbox lets the app write only where the user says in this panel.
enum AttachmentSavePanel {
    /// The file the user chose, or nil. `name` is the attachment's, made safe (`AttachmentRow.filename`).
    @MainActor
    static func ask(_ name: String) async -> URL? {
        let panel = make(name)
        let window = NSApp.windows.first { $0.identifier?.rawValue == "main" && $0.isVisible }
        let response = if let window { await panel.beginSheetModal(for: window) } else { await panel.begin() }
        return response == .OK ? panel.url : nil
    }

    @MainActor
    static func make(_ name: String) -> NSSavePanel {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = name
        // So that `photo.jpg.command` never reads as a picture.
        panel.isExtensionHidden = false
        return panel
    }
}
