import MailFeature
import PillarAuth
import PillarAvatars
import PillarStore
import PillarUI
import SwiftUI

/// The signed-in window: the mailboxes, the inbox's conversations, and the pane that will show the one selected.
struct MailView: View {
    private enum Mailbox { case inbox }

    let auth: AuthModel
    let mail: MailModel
    @State private var mailbox: Mailbox? = .inbox
    @State private var selection: InboxThread.ID?

    var body: some View {
        NavigationSplitView {
            List(selection: $mailbox) {
                Label("Inbox", systemImage: "tray").tag(Mailbox.inbox)
            }
            // The one mailbox there is, so it stays selected. A list lets its last selected row be deselected.
            .onChange(of: mailbox) { if mailbox == nil { mailbox = .inbox } }
            .navigationSplitViewColumnWidth(min: 150, ideal: 180, max: 260)
        } content: {
            inbox
                .navigationTitle("Inbox")
                .navigationSplitViewColumnWidth(min: 300, ideal: 360, max: 520)
        } detail: {
            // The stack keeps the column's width when there is nothing in it.
            ZStack {
                // Empty while a conversation is selected: nothing here shows one yet.
                if !mail.threads.contains(where: { $0.id == selection }) {
                    ContentUnavailableView("No Conversation Selected", systemImage: "envelope")
                }
            }
            .navigationSplitViewColumnWidth(min: 300, ideal: 560)
        }
        .environment(\.contactPhotos, mail.contactPhotos)
        .environment(\.domainIcons, mail.domainIcons)
        // Once per sign-in, once the launch restore has answered: until then no token can be had.
        .task(id: auth.state == .starting) {
            if auth.state != .starting { await mail.refresh() }
        }
    }

    private var inbox: some View {
        List(selection: $selection) {
            if let note = mail.syncNote {
                // Syncs repeat, so a failed one is over mail already listed: Try Again asks again, as Get New Mail does.
                InboxSyncNote(
                    note: note, offersGmailAccess: mail.offersGmailAccess, onGrantAccess: grantGmailAccess,
                    onRetry: tryAgain)
                    .selectionDisabled()
            }
            ForEach(mail.threads) { thread in
                InboxRow(thread: thread)
                    .redactedMail()
                    .padding(.vertical, 4)
            }
        }
        .overlay { InboxPlaceholder(mail: mail, onGrantAccess: grantGmailAccess, onRetry: tryAgain) }
        .safeAreaInset(edge: .bottom) { OutgoingMailNotes(mail: mail) }
    }

    /// Recovers the sign-in, then syncs, as Get New Mail does.
    private func tryAgain() async {
        await auth.resume { await mail.refresh() }
    }

    /// "Give Pillar Access to Gmail": asks Google, then syncs once access is granted.
    private func grantGmailAccess() async {
        await mail.grantGmailAccess(googleListedTheScope: auth.googleListsGmailAccess) {
            await auth.requestGmailAccess()
        }
    }
}
