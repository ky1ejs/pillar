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
    @State private var triage: InboxTriage

    init(auth: AuthModel, mail: MailModel) {
        self.auth = auth
        self.mail = mail
        _triage = State(initialValue: InboxTriage(auth: auth, mail: mail))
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
            // The stack keeps the column's width when there is nothing in it.
            ZStack {
                // Empty while a conversation is selected: nothing here shows one yet.
                if !mail.threads.contains(where: { triage.selection.contains($0.id) }) {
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
        @Bindable var triage = triage
        return List(selection: $triage.selection) {
            if let note = mail.syncNote {
                InboxSyncNote(note: note, offersGmailAccess: mail.offersGmailAccess, onGrantAccess: grantGmailAccess)
                    .selectionDisabled()
            }
            ForEach(mail.threads) { thread in
                InboxRow(thread: thread)
                    .redactedMail()
                    .padding(.vertical, 4)
                    .swipeActions(edge: .leading) {
                        TriageButton(command: .archive, triage: triage, ids: [thread.id]).tint(Theme.tintFill)
                    }
                    .swipeActions(edge: .trailing) {
                        TriageButton(command: .trash, triage: triage, ids: [thread.id]).tint(Theme.error)
                    }
            }
        }
        // On a row that isn't selected it acts on that row, and on a selected one on all that are.
        .contextMenu(forSelectionType: InboxThread.ID.self) { ids in
            if !ids.isEmpty {
                ForEach(InboxTriage.Command.allCases, id: \.self) { TriageButton(command: $0, triage: triage, ids: ids) }
            }
        }
        .onDeleteCommand(perform: triage.canPerform(on: triage.selection) ? { triage.perform(.trash, on: triage.threads(triage.selection)) } : nil)
        .onChange(of: mail.threads) { triage.threadsChanged() }
        .overlay { InboxPlaceholder(mail: mail, onGrantAccess: grantGmailAccess) }
        .parkedEditsNote(mail: mail, accountID: auth.mailAccountID) { await mail.refresh() }
        .toolbar {
            ToolbarItemGroup {
                ForEach(InboxTriage.Command.allCases, id: \.self) { command in
                    TriageButton(command: command, triage: triage)
                        .help(command.title(marksUnread: triage.marksUnread(triage.selection)))
                }
            }
        }
        .focusedSceneValue(\.inboxTriage, triage)
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) {
            triage.isBehind = ($0.object as? NSWindow)?.identifier?.rawValue != "main"
        }
        // Hidden or minimised, with no other window to take over.
        .onReceive(
            NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)
                .merge(with: NotificationCenter.default.publisher(for: NSWindow.didMiniaturizeNotification))
        ) {
            if ($0.object as? NSWindow)?.identifier?.rawValue == "main" { triage.isBehind = true }
        }
        .alert(
            triage.failure ?? "", isPresented: Binding { triage.failure != nil } set: { if !$0 { triage.failure = nil } }
        ) {
            Button("OK", role: .cancel) {}
        }
    }

    /// "Give Pillar Access to Gmail": asks Google, then syncs once access is granted.
    private func grantGmailAccess() async {
        await mail.grantGmailAccess(googleListedTheScope: auth.googleListsGmailAccess) {
            await auth.requestGmailAccess()
        }
    }
}
