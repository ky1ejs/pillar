import AppKit
import MailFeature
import PillarRoot
import PillarStore
import PillarSync
import SwiftUI
import Testing
@testable import PillarMac

/// Archive, Move to Trash and Mark as Read or Unread, from the app's window to the fake Gmail. In `MacRootTests`, whose
/// launches start the one fake Gmail.
extension MacRootTests {
    /// A way to an action, but for the Message menu, which is the app's own window's (`theMessageMenuActs...`).
    enum Way: CaseIterable { case toolbar, contextMenu }

    /// The app's window on the fixture's inbox, with the list focused and `rows` selected in it.
    private func inbox(_ root: AppRoot, selecting rows: IndexSet) async throws -> (window: TestWindow, list: NSTableView) {
        let window = TestWindow(MainWindowView(session: root.session, mail: root.mail))
        try await eventually { window.lists.contains(Self.fixture.count) }
        let list = try #require(window.tables.last)
        #expect(window.window.makeFirstResponder(list))
        list.selectRowIndexes(rows, byExtendingSelection: false)
        return (window, list)
    }

    /// The menu a right click on `row` opens, or one under the last row.
    private func contextMenu(of list: NSTableView, row: Int) throws -> NSMenu? {
        let rect = row < list.numberOfRows ? list.rect(ofRow: row) : list.rect(ofRow: list.numberOfRows - 1).offsetBy(dx: 0, dy: 200)
        let event = try #require(NSEvent.mouseEvent(
            with: .rightMouseDown, location: list.convert(CGPoint(x: rect.midX, y: rect.midY), to: nil), modifierFlags: [],
            timestamp: 0, windowNumber: list.window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        return list.menu(for: event)
    }

    /// Runs what a full swipe of `row` from `edge` runs. AppKit keeps an action's handler to itself.
    private func swipe(_ list: NSTableView, row: Int, edge: NSTableView.RowActionEdge, expecting title: String) throws {
        let actions = try #require(list.delegate?.tableView?(list, rowActionsForRow: row, edge: edge))
        #expect(actions.map(\.title) == [title])
        typealias Handler = @convention(block) (NSTableViewRowAction, Int) -> Void
        let action = try #require(actions.first)
        let handler = try #require(action.value(forKey: "_handler"))
        unsafeBitCast(handler as AnyObject, to: Handler.self)(action, row)
    }

    private func press(_ title: String, by way: Way, in window: TestWindow, _ list: NSTableView) async throws {
        switch way {
        case .toolbar:
            try await eventually(seen: { "\(window.toolbar)" }) { window.toolbar.contains { $0 == (title, true) } }
            #expect(window.pressInToolbar(title))
        case .contextMenu:
            let row = try #require(list.selectedRowIndexes.first)
            let menu = try #require(try contextMenu(of: list, row: row))
            menu.performActionForItem(at: try #require(menu.items.firstIndex { $0.title == title }))
        }
    }

    /// The messages of `threads`, as the inbox's rows stand for them.
    private func messages(of threads: [String], in root: AppRoot) -> Set<String> {
        Set(root.mail.threads.filter { threads.contains($0.id) }.flatMap(\.visibleMessageIDs))
    }

    /// Waits until Gmail has every edit, so that none of this launch's reaches the next test's fake Gmail.
    private func delivered(_ root: AppRoot) async throws {
        let account = try #require(root.session.auth.mailAccountID)
        try await eventually { try root.mail.store.pendingArchives(accountID: account).isEmpty }
    }

    // MARK: Each action

    /// Each action reaches Gmail for one conversation and for three that aren't neighbours, which is one request.
    @Test(arguments: [[1], [0, 2, 4]] as [IndexSet], Way.allCases)
    func anActionReachesGmail(rows: IndexSet, way: Way) async throws {
        for title in ["Archive", "Move to Trash", "Mark as Read or Unread"] {
            defer { cleanUp() }
            let root = launch("signed-in")
            let (window, list) = try await inbox(root, selecting: rows)
            defer { window.close() }
            let threads = rows.map { Self.fixture[$0] }
            let targets = messages(of: threads, in: root)
            // The second row is read, and of the three two are unread.
            let word = rows.count == 1 ? "Mark as Unread" : "Mark as Read"

            try await press(title.hasPrefix("Mark") ? word : title, by: way, in: window, list)

            let leaves = !title.hasPrefix("Mark")
            try await eventually { root.mail.threads.count == (leaves ? Self.fixture.count - rows.count : Self.fixture.count) }
            func isDone(_ labels: Set<String>) -> Bool {
                switch title {
                case "Archive": !labels.contains(Label.inboxID) && !labels.contains(Label.trashID)
                case "Move to Trash": !labels.contains(Label.inboxID) && labels.contains(Label.trashID)
                default: labels.contains(Label.inboxID) && labels.contains(Label.unreadID) == (rows.count == 1)
                }
            }
            // Only the two unread of the three need an edit.
            let edited = leaves || rows.count == 1 ? targets : ["m-lunch-2", "m-receipt-1"]
            try await eventually(seen: { "\(title): \(FakeGmailServer.editedLabels)" }) {
                let labels = FakeGmailServer.editedLabels
                return Set(labels.keys) == edited && labels.values.allSatisfy(isDone)
            }
            // One conversation's Trash has an endpoint of its own (decision 0086).
            #expect(FakeGmailServer.archiveAttemptCount == (title == "Move to Trash" && rows.count == 1 ? 0 : 1))
            #expect(Set(root.mail.threads.filter(\.isUnread).map(\.id)) == (leaves
                ? Set(["t-lunch", "t-receipt"]).subtracting(threads) : rows.count == 1 ? ["t-lunch", "t-alias", "t-receipt"] : []))
        }
    }

    /// The swipes act on their own row, whatever is selected.
    @Test(arguments: [(NSTableView.RowActionEdge.leading, "Archive"), (.trailing, "Move to Trash")])
    func aSwipeActsOnItsRow(edge: NSTableView.RowActionEdge, title: String) async throws {
        defer { cleanUp() }
        let root = launch("signed-in")
        let (window, list) = try await inbox(root, selecting: [0])
        defer { window.close() }

        try swipe(list, row: 2, edge: edge, expecting: title)

        try await eventually { root.mail.threads.map(\.id) == ["t-lunch", "t-alias", "t-garden", "t-receipt"] }
        try await eventually { FakeGmailServer.editedLabels.keys.sorted() == ["m-news-1"] }
        #expect(FakeGmailServer.editedLabels["m-news-1"]?.contains(Label.trashID) == (title != "Archive"))
        #expect(list.selectedRowIndexes == [0])
    }

    /// As in any Mac list: on a row that isn't selected the menu acts on that row, and under the rows there is none.
    @Test func aContextMenuOnAnotherRowLeavesTheSelection() async throws {
        defer { cleanUp() }
        let root = launch("signed-in")
        let (window, list) = try await inbox(root, selecting: [0, 1])
        defer { window.close() }
        try await eventually { window.toolbar.allSatisfy(\.isEnabled) }

        let menu = try #require(try contextMenu(of: list, row: 3))
        #expect(menu.items.map(\.title) == ["Archive", "Move to Trash", "Mark as Unread"])
        #expect(try contextMenu(of: list, row: 0)?.items.map(\.title) == ["Archive", "Move to Trash", "Mark as Read"])
        #expect(try contextMenu(of: list, row: 99)?.items.isEmpty != false)
        menu.performActionForItem(at: 0)

        try await eventually { root.mail.threads.map(\.id) == ["t-lunch", "t-alias", "t-news", "t-receipt"] }
        #expect(list.selectedRowIndexes == [0, 1])
        try await delivered(root)
    }

    /// A menu left open does what it says to the conversations it was opened on, whatever a sync did to them meanwhile.
    @Test func aContextMenuLeftOpenDoesWhatItSays() async throws {
        defer { cleanUp() }
        let root = launch("signed-in")
        let (window, list) = try await inbox(root, selecting: [0, 1, 3])
        defer { window.close() }
        try await eventually { window.toolbar.allSatisfy(\.isEnabled) }
        let menu = try #require(try contextMenu(of: list, row: 0))
        #expect(menu.items.map(\.title) == ["Archive", "Move to Trash", "Mark as Read"])
        let account = try #require(root.session.auth.mailAccountID)
        try await root.mail.syncer.markRead(threadID: "t-lunch", accountID: account, messageIDs: ["m-lunch-1", "m-lunch-2"])
        try await root.mail.syncer.archive(threadID: "t-garden", accountID: account)
        try await eventually { root.mail.threads.filter(\.isUnread).map(\.id) == ["t-receipt"] && list.numberOfRows == 4 }

        menu.performActionForItem(at: 2)
        menu.performActionForItem(at: 1)
        try await eventually { root.mail.threads.map(\.id) == ["t-news", "t-receipt"] }
        try await delivered(root)
        let labels = FakeGmailServer.editedLabels
        #expect(labels.keys.sorted() == ["m-alias-1", "m-garden-1", "m-lunch-1", "m-lunch-2"])
        #expect(labels.values.allSatisfy { $0.contains(Label.trashID) && !$0.contains(Label.unreadID) })
    }

    /// Marking read leaves a reply that the list hasn't shown yet unread, for one conversation as for several.
    @Test(arguments: [["t-lunch"], ["t-lunch", "t-receipt"]] as [Set<String>])
    func markingReadLeavesALaterReply(selection: Set<String>) async throws {
        defer { cleanUp() }
        let root = launch("signed-in")
        await root.session.auth.start()
        await root.mail.refresh()
        try await eventually { root.mail.threads.count == Self.fixture.count }
        let triage = InboxTriage(auth: root.session.auth, mail: root.mail)
        FakeGmailServer.serve(.offline)
        try root.mail.store.apply(SyncBatch(messages: [Message(
            id: "m-new", threadID: "t-lunch", internalDate: .now, labelIDs: [Label.inboxID, Label.unreadID], snippet: "",
            headers: MessageHeaders(subject: "Lunch", from: EmailAddress(address: "ada@example.com")))]))

        triage.perform(.toggleRead, on: triage.threads(selection))

        let account = try #require(root.session.auth.mailAccountID)
        func queued() throws -> [String] { try root.mail.store.pendingArchives(accountID: account).flatMap(\.messageIDs).sorted() }
        try await eventually { try !queued().isEmpty }
        #expect(try queued() == (selection.count == 1 ? ["m-lunch-2"] : ["m-lunch-2", "m-receipt-1"]))
        #expect(try root.mail.store.threadRows(ids: Array(selection)).filter(\.isUnread).map(\.id) == ["t-lunch"])
        // Nothing of this launch's reaches the next test's fake Gmail.
        await root.mail.syncer.cancel()
    }

    // MARK: The selection

    /// The Delete key trashes what is selected, and the selection moves to the conversation below, or above from the last one.
    /// The list keeps the focus, so the key can be pressed again. Held down, it trashes nothing more.
    @Test(arguments: [
        ([0], "t-alias"), ([2], "t-garden"), ([4], "t-garden"), ([0, 2], "t-garden"), ([1, 4], "t-garden"),
        ([2, 3, 4], "t-alias"), ([0, 1, 2, 3, 4], nil),
    ] as [(IndexSet, String?)])
    func theSelectionMovesOn(rows: IndexSet, next: String?) async throws {
        defer { cleanUp() }
        let root = launch("signed-in")
        let (window, list) = try await inbox(root, selecting: rows)
        defer { window.close() }
        try await eventually { window.toolbar.allSatisfy(\.isEnabled) && !window.text.contains("No Conversation Selected") }

        try await window.press(51, repeats: 4)

        let left = Self.fixture.enumerated().filter { !rows.contains($0.offset) }.map(\.element)
        try await eventually { root.mail.threads.map(\.id) == left && list.numberOfRows == left.count }
        let selected = next.flatMap(left.firstIndex).map { IndexSet(integer: $0) } ?? []
        try await eventually(seen: { "\(list.selectedRowIndexes)" }) { list.selectedRowIndexes == selected }
        // The reading pane says so when nothing is selected, and nothing can then be done.
        try await eventually { window.text.contains("No Conversation Selected") == (next == nil) }
        try await eventually { window.toolbar.map(\.isEnabled) == Array(repeating: next != nil, count: 3) }
        #expect(window.window.firstResponder === list)
        try await delivered(root)
    }

    /// Marking leaves the selection, and the words then offer the way back.
    @Test func markingKeepsTheSelection() async throws {
        defer { cleanUp() }
        let root = launch("signed-in")
        let (window, list) = try await inbox(root, selecting: [0, 1])
        defer { window.close() }

        for (title, unread) in [("Mark as Read", ["t-receipt"]), ("Mark as Unread", ["t-lunch", "t-alias", "t-receipt"])] {
            try await press(title, by: .toolbar, in: window, list)
            try await eventually { root.mail.threads.filter(\.isUnread).map(\.id) == unread }
            #expect(list.selectedRowIndexes == [0, 1])
        }
        try await delivered(root)
    }

    /// Two presses of a key before the first is in the store: the second acts on the next conversation, and the selection never
    /// stops on one that is leaving.
    @Test func aSecondPressActsOnTheNextConversation() async throws {
        defer { cleanUp() }
        let root = launch("signed-in")
        await root.session.auth.start()
        await root.mail.refresh()
        try await eventually { root.mail.threads.count == Self.fixture.count }
        let triage = InboxTriage(auth: root.session.auth, mail: root.mail)
        triage.selection = ["t-garden"]

        triage.perform(.archive, on: triage.threads(triage.selection))
        #expect(triage.selection == ["t-receipt"])
        triage.perform(.archive, on: triage.threads(triage.selection))
        #expect(triage.selection == ["t-news"])
        // What is leaving can't be acted on again.
        #expect(!triage.canPerform(on: ["t-garden", "t-receipt"]))

        try await eventually { root.mail.threads.map(\.id) == ["t-lunch", "t-alias", "t-news"] }
        #expect(triage.failure == nil)
        try await delivered(root)
    }

    /// Archived on another device: nothing else is selected in its place, since nobody asked to read that. Nor is it selected
    /// when it comes back.
    @Test func aConversationThatGoesByItselfIsDeselected() async throws {
        defer { cleanUp() }
        let root = launch("signed-in")
        let (window, list) = try await inbox(root, selecting: [1])
        defer { window.close() }
        try await eventually { window.toolbar.allSatisfy(\.isEnabled) }

        let account = try #require(root.session.auth.mailAccountID)
        _ = try root.mail.store.archive(threadID: "t-alias", accountID: account)

        try await eventually { list.numberOfRows == Self.fixture.count - 1 }
        try await eventually { list.selectedRowIndexes.isEmpty && window.text.contains("No Conversation Selected") }

        _ = try root.mail.store.setLabel(threadID: "t-alias", accountID: account, labelID: Label.inboxID, add: true)
        try await eventually { list.numberOfRows == Self.fixture.count }
        // Nothing says that it won't be selected, so this gives it a moment.
        try await Task.sleep(for: .milliseconds(100))
        #expect(list.selectedRowIndexes.isEmpty && window.text.contains("No Conversation Selected"))
    }

    // MARK: The queue

    /// Offline, the list changes at once and Gmail gets the edits with the next sync that reaches it.
    @Test func offlineActionsReachGmailLater() async throws {
        defer { cleanUp() }
        let root = launch("signed-in")
        let (window, list) = try await inbox(root, selecting: [0, 1, 2])
        defer { window.close() }
        try await eventually { window.toolbar.allSatisfy(\.isEnabled) }
        FakeGmailServer.serve(.offline)

        try await press("Move to Trash", by: .toolbar, in: window, list)
        try await eventually { root.mail.threads.map(\.id) == ["t-garden", "t-receipt"] }
        let account = try #require(root.session.auth.mailAccountID)
        #expect(Set(try root.mail.store.pendingArchives(accountID: account).map(\.threadID)) == ["t-lunch", "t-alias", "t-news"])
        await root.mail.refresh()
        #expect(!window.text.contains("Retry Mailbox Edits"))

        // A retry waits 5 seconds after Gmail couldn't be reached (decision 0082).
        FakeGmailServer.serve(.fixture)
        try await eventually {
            FakeGmailServer.editedLabels.keys.sorted() == ["m-alias-1", "m-lunch-1", "m-lunch-2", "m-news-1"]
        }
        try await eventually { try root.mail.store.pendingArchives(accountID: account).isEmpty }
        #expect(root.mail.threads.map(\.id) == ["t-garden", "t-receipt"])
    }

    /// An edit Gmail refuses for good shows the iPhone's note, whose button sends it again.
    @Test func aRefusedActionCanBeRetried() async throws {
        defer { cleanUp() }
        let root = launch("signed-in")
        FakeGmailServer.serve(.archiveRefusedOnce)
        let (window, list) = try await inbox(root, selecting: [0])
        defer { window.close() }
        #expect(!window.text.contains("Some mailbox edits couldn’t be synced"))

        try await press("Archive", by: .toolbar, in: window, list)
        try await eventually(seen: { window.text }) { window.text.contains("Some mailbox edits couldn’t be synced") }
        #expect(!root.mail.threads.contains { $0.id == "t-lunch" })
        #expect(window.press(titled: "Retry Mailbox Edits"))

        try await eventually { FakeGmailServer.editedLabels["m-lunch-2"]?.contains(Label.inboxID) == false }
        try await eventually { !window.text.contains("Some mailbox edits couldn’t be synced") }
    }

    /// The store can refuse the edit. The selection then goes back, and the window says so.
    @Test func anActionThatCantBeQueuedGivesTheSelectionBack() async throws {
        defer { cleanUp() }
        let root = launch("signed-in")
        await root.session.auth.start()
        await root.mail.refresh()
        try await eventually { root.mail.threads.count == Self.fixture.count }
        let mail = MailModel(
            store: root.mail.store, syncer: FullDisk(), attachments: root.mail.attachments, sender: root.mail.sender,
            drafts: root.mail.drafts)
        let triage = InboxTriage(auth: root.session.auth, mail: mail)

        for (selection, title) in [
            (["t-lunch"], "Conversation Couldn't Be Updated"), (["t-lunch", "t-news"], "Conversations Couldn't Be Updated"),
        ] as [(Set<String>, String)] {
            triage.selection = selection
            triage.perform(.archive, on: triage.threads(selection))
            #expect(triage.selection != selection)

            try await eventually { triage.failure == title }
            #expect(triage.selection == selection && triage.canPerform(on: selection))
            triage.failure = nil
        }
    }

    // MARK: Captures

    /// The toolbar over three selected conversations, in each appearance, and the window at its smallest.
    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua], [CGSize(width: 1100, height: 720), MainWindowView.minimumSize])
    func capturesOfTheTriage(appearance: NSAppearance.Name, size: CGSize) async throws {
        defer { cleanUp() }
        let suffix = (size == MainWindowView.minimumSize ? "smallest-" : "") + (appearance == .aqua ? "light" : "dark")
        for (rows, name) in [([], "none"), ([1], "one"), ([0, 2, 3], "several")] as [(IndexSet, String)] {
            let root = launch("signed-in")
            await root.session.auth.start()
            await root.mail.refresh()
            try await eventually { root.mail.threads.count == Self.fixture.count }
            try capture(
                MainWindowView(session: root.session, mail: root.mail).environment(\.appearsActive, true),
                named: "triage-\(name)-\(suffix)", size: size, appearance: appearance, inFront: true, titleBar: true
            ) { host in
                let list = try #require(tables(in: host).last)
                list.window?.makeFirstResponder(list)
                list.selectRowIndexes(rows, byExtendingSelection: false)
            }
        }
    }

    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua])
    func capturesOfARefusedAction(appearance: NSAppearance.Name) async throws {
        defer { cleanUp() }
        let root = launch("signed-in")
        FakeGmailServer.serve(.archiveRefusedOnce)
        await root.session.auth.start()
        await root.mail.refresh()
        try await eventually { !root.mail.threads.isEmpty }
        let account = try #require(root.session.auth.mailAccountID)
        try await root.mail.syncer.archive(threadID: "t-lunch", accountID: account)
        try await eventually { try root.mail.store.pendingArchives(accountID: account).first?.isParked == true }
        try await capture(
            MainWindowView(session: root.session, mail: root.mail).environment(\.appearsActive, true),
            named: "triage-refused-" + (appearance == .aqua ? "light" : "dark"), size: CGSize(width: 1100, height: 720),
            appearance: appearance, titleBar: true
        ) { host in
            // The note takes its room from the list.
            (tables(in: host).last?.enclosingScrollView?.contentInsets.bottom ?? 0) > 0
        }
    }
}

/// A store that takes no edit, as on a full disk.
private struct FullDisk: MailSyncing {
    private func refuse() throws { throw CocoaError(.fileWriteOutOfSpace) }

    func sync() async throws -> SyncEngine.Outcome { .full }
    func cancelSync() async {}
    func cancel() async {}
    func archive(threadID: String, accountID: String) async throws { try refuse() }
    func bulkEdit(threadIDs: Set<String>, accountID: String, edit: BulkMailboxEdit) async throws { try refuse() }
    func trash(threadID: String, accountID: String, visibleMessageIDs: Set<String>?) async throws { try refuse() }
    func setSnooze(threadID: String, accountID: String, returnAt: Date?) async throws { try refuse() }
    func setLabel(threadID: String, accountID: String, labelID: String, add: Bool) async throws { try refuse() }
    func markRead(threadID: String, accountID: String, messageIDs: Set<String>) async throws { try refuse() }
}
