import MailFeature
import PillarAuth
import PillarAvatars
import PillarStore
import PillarUI
import SwiftUI

/// The signed-in window: the mailboxes, the inbox's conversations, and the pane that shows the one selected.
struct MailView: View {
    private enum Mailbox { case inbox }

    let auth: AuthModel
    let mail: MailModel
    @State private var mailbox: Mailbox? = .inbox
    @State private var selection: InboxThread.ID?
    @State private var pane: ReadingPaneModel

    /// `pane`: the reading pane's model, for a test that looks at it.
    init(auth: AuthModel, mail: MailModel, pane: ReadingPaneModel? = nil) {
        self.auth = auth
        self.mail = mail
        _pane = State(initialValue: pane ?? ReadingPaneModel(mail: mail))
    }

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
            ReadingPane(
                pane: pane, auth: auth, mail: mail, selection: Set(mail.threads.map(\.id).filter { $0 == selection }))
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
                InboxSyncNote(note: note, offersGmailAccess: mail.offersGmailAccess, onGrantAccess: grantGmailAccess)
                    .selectionDisabled()
            }
            ForEach(mail.threads) { thread in
                InboxRow(thread: thread)
                    .redactedMail()
                    .padding(.vertical, 4)
            }
        }
        // Space and Shift-Space scroll the open conversation, as in Apple Mail. The other keys stay with the list.
        .onKeyPress(keys: [.space], phases: [.down, .repeat]) { pane.scroll($0) }
        .overlay { InboxPlaceholder(mail: mail, onGrantAccess: grantGmailAccess) }
    }

    /// "Give Pillar Access to Gmail": asks Google, then syncs once access is granted.
    private func grantGmailAccess() async {
        await mail.grantGmailAccess(googleListedTheScope: auth.googleListsGmailAccess) {
            await auth.requestGmailAccess()
        }
    }
}
