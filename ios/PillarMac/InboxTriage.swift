import MailFeature
import PillarAuth
import PillarStore
import PillarUI
import SwiftUI

/// The inbox's selection, and what Archive, Move to Trash and Mark as Read or Unread do to it. One action on several
/// conversations is one change in the queue (decision 0086).
@MainActor @Observable
final class InboxTriage {
    enum Command: CaseIterable {
        case archive, trash, toggleRead

        func title(marksUnread: Bool) -> String {
            switch self {
            case .archive: "Archive"
            case .trash: "Move to Trash"
            case .toggleRead: marksUnread ? "Mark as Unread" : "Mark as Read"
            }
        }

        func icon(marksUnread: Bool) -> String {
            switch self {
            case .archive: "archivebox"
            case .trash: "trash"
            case .toggleRead: marksUnread ? "envelope.badge" : "envelope.open"
            }
        }
    }

    /// The conversations selected in the list.
    var selection: Set<InboxThread.ID> = []
    /// What the alert says of an action that couldn't be queued, while it shows.
    var failure: String?
    /// Whether the inbox's window isn't in front: another is, such as Settings, or it is hidden or minimised. The Message menu
    /// then does nothing: Command-Delete in Settings mustn't trash mail, and in tests SwiftUI went on giving the menu this inbox.
    var isBehind = false
    /// The conversations whose archive or trash is being queued: still in the list, and no longer there to act on.
    private var leaving: Set<InboxThread.ID> = []
    private let auth: AuthModel
    private let mail: MailModel

    init(auth: AuthModel, mail: MailModel) {
        self.auth = auth
        self.mail = mail
    }

    /// The conversations an action on `ids` acts on. None while there is no account to act for.
    func threads(_ ids: Set<InboxThread.ID>) -> [InboxThread] {
        guard auth.mailAccountID != nil else { return [] }
        return mail.threads.filter { ids.contains($0.id) && !leaving.contains($0.id) }
    }

    func canPerform(on ids: Set<InboxThread.ID>) -> Bool { !threads(ids).isEmpty }

    /// Whether `.toggleRead` marks `ids` unread: when there is something to act on and it is all read.
    func marksUnread(_ ids: Set<InboxThread.ID>) -> Bool {
        let threads = threads(ids)
        return !threads.isEmpty && !threads.contains(where: \.isUnread)
    }

    /// Queues the action. Archive and Move to Trash move the selection on at once, so a second press of the key acts on the
    /// next conversation, and give it back if the action can't be queued. `shown` is the conversations as the person saw them:
    /// it decides which way `.toggleRead` goes. A key held down acts once.
    func perform(_ command: Command, on shown: [InboxThread]) {
        if let event = NSApp.currentEvent, event.type == .keyDown, event.isARepeat { return }
        let threads = shown.filter { !leaving.contains($0.id) }
        guard let accountID = auth.mailAccountID, !threads.isEmpty else { return }
        let actions = ThreadTriageActions(auth: auth, mail: mail, accountID: accountID)
        let marksUnread = !threads.contains(where: \.isUnread)
        let acted = Set(threads.map(\.id))
        let before = selection
        if command != .toggleRead {
            let rows = mail.threads.map(\.id).filter { !leaving.contains($0) }
            selection = Self.selection(before, after: acted, leave: rows)
            leaving.formUnion(acted)
        }
        let after = selection
        Task {
            defer { leaving.subtract(acted) }
            do {
                switch (command, threads.count) {
                // One conversation's Trash and Mark as Read name the messages its row stands for, and leave a new reply alone.
                case (.archive, 1): try await actions.archive(threads[0].id)
                case (.trash, 1): try await actions.moveToTrash(threads[0].id, visibleMessageIDs: threads[0].visibleMessageIDs)
                case (.toggleRead, 1) where !marksUnread:
                    try await actions.markRead(threads[0].id, messageIDs: threads[0].visibleMessageIDs)
                case (.archive, _): try await actions.apply(.archive, to: acted)
                case (.trash, _): try await actions.apply(.trash, to: acted)
                case (.toggleRead, _):
                    let seen = Set(threads.flatMap(\.visibleMessageIDs))
                    try await actions.apply(marksUnread ? .markUnread : .markRead(messageIDs: seen), to: acted)
                }
            } catch {
                if selection == after { selection = before }
                if !(error is CancellationError) {
                    failure = threads.count == 1 ? "Conversation Couldn't Be Updated" : "Conversations Couldn't Be Updated"
                }
            }
        }
    }

    /// What is selected once `acted` have left `rows`: what else was selected, or the conversation below the lowest of them,
    /// or above when none is below. An action on a conversation that wasn't selected changes nothing.
    static func selection(
        _ selection: Set<InboxThread.ID>, after acted: Set<InboxThread.ID>, leave rows: [InboxThread.ID]
    ) -> Set<InboxThread.ID> {
        let rest = selection.subtracting(acted)
        guard rest.isEmpty, !selection.isEmpty, let last = rows.lastIndex(where: acted.contains) else { return rest }
        let next = rows[last...].first { !acted.contains($0) } ?? rows[..<last].last { !acted.contains($0) }
        return next.map { [$0] } ?? []
    }

    /// Drops what the list no longer shows, such as a conversation archived on another device.
    func threadsChanged() {
        selection.formIntersection(mail.threads.map(\.id))
    }
}

/// The button for one action, with the words that fit the conversations it acts on, disabled when there are none. The
/// Message menu, the toolbar, a row's context menu and its swipes all show this one.
struct TriageButton: View {
    let command: InboxTriage.Command
    /// Nil where no inbox is in front.
    let triage: InboxTriage?
    /// What it acts on; nil for what is selected.
    var ids: Set<InboxThread.ID>?

    var body: some View {
        let ids = ids ?? triage?.selection ?? []
        let threads = triage?.threads(ids) ?? []
        let marksUnread = triage?.marksUnread(ids) ?? false
        Button(command.title(marksUnread: marksUnread), systemImage: command.icon(marksUnread: marksUnread)) {
            guard let triage else { return }
            // A menu can stay open through a sync: it does what it said as it opened. Only a selection that has changed since
            // is read again, for a shortcut of a menu that isn't open and was drawn for an earlier one.
            let acted = self.ids ?? triage.selection
            triage.perform(command, on: acted == ids ? threads : triage.threads(acted))
        }
        .disabled(threads.isEmpty)
    }
}

extension FocusedValues {
    /// The inbox of the window in front, or of the last one that had an inbox.
    @Entry var inboxTriage: InboxTriage?
}

/// The Message menu: every action on the selected conversations, with its shortcut, as Apple Mail has them. The Delete key
/// alone is the list's (`MailView`), so that a text field keeps its own.
struct MessageCommands: Commands {
    @FocusedValue(\.inboxTriage) private var triage

    var body: some Commands {
        CommandMenu("Message") { MessageMenu(inbox: triage) }
    }
}

private struct MessageMenu: View {
    let inbox: InboxTriage?

    var body: some View {
        let triage = inbox?.isBehind == true ? nil : inbox
        TriageButton(command: .toggleRead, triage: triage).keyboardShortcut("u", modifiers: [.shift, .command])
        Divider()
        TriageButton(command: .archive, triage: triage).keyboardShortcut("a", modifiers: [.control, .command])
        TriageButton(command: .trash, triage: triage).keyboardShortcut(.delete, modifiers: .command)
    }
}
