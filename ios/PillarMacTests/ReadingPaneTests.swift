import AppKit
import MailFeature
import MailWeb
import PillarRoot
import PillarStore
import PillarSync
import SwiftUI
import Testing
import WebKit
@testable import PillarMac

/// The reading pane, from the app's window on the fake Gmail. In `MacRootTests`, whose launches start the one fake Gmail.
extension MacRootTests {
    /// What a test changes while a window shows it.
    @Observable
    final class Front { var isInFront = true }

    /// The signed-in window, its list with the fixture's inbox and the focus. A test's window is never the one in front, so
    /// `front` says whether it is.
    private func inbox(
        _ root: AppRoot, pane: ReadingPaneModel, front: Front = Front(), kept: KeptMailPages? = nil
    ) async throws -> (window: TestWindow, list: NSTableView) {
        struct InFront<Content: View>: View {
            let front: Front
            let content: Content
            var body: some View { content.environment(\.appearsActive, front.isInFront) }
        }
        await root.session.auth.start()
        let window = TestWindow(
            InFront(front: front, content: MailView(auth: root.session.auth, mail: root.mail, pane: pane))
                .environment(\.keptMailPages, kept))
        try await eventually { window.lists.contains(Self.fixture.count) }
        let list = try #require(window.tables.last)
        #expect(window.window.makeFirstResponder(list))
        return (window, list)
    }

    private func close(_ window: TestWindow) {
        // Lets SwiftUI take its views down, as a closed window does.
        window.window.contentView = nil
        window.close()
    }

    private func unread(_ root: AppRoot) -> [String] { root.mail.threads.filter(\.isUnread).map(\.id) }

    /// Waits until Gmail has every edit, so that none of this launch's reaches the next test's fake Gmail.
    private func delivered(_ root: AppRoot, _ mail: MailModel? = nil) async throws {
        let account = try #require(root.session.auth.mailAccountID)
        try await eventually { try (mail ?? root.mail).store.pendingArchives(accountID: account).isEmpty }
    }

    // MARK: Selecting

    /// A click on a conversation opens it: the pane's model has its messages in order, and the pane shows each. It is then
    /// read, in the list and, by the queue the iPhone uses, in Gmail.
    @Test func selectingAConversationShowsItAndMarksItRead() async throws {
        defer { cleanUp() }
        let root = launch("signed-in")
        let pane = ReadingPaneModel(mail: root.mail)
        let (window, list) = try await inbox(root, pane: pane)
        defer { close(window) }
        #expect(window.text.contains("No Conversation Selected"))
        #expect(unread(root) == ["t-lunch", "t-receipt"])

        list.selectRowIndexes([0], byExtendingSelection: false)

        try await eventually { pane.thread != nil }
        #expect(pane.thread?.messages.map(\.id) == ["m-lunch-1", "m-lunch-2"])
        try await eventually { unread(root) == ["t-receipt"] }
        try await eventually { try window.labels(ofRowsIn: list).first?.contains("Unread") == false }
        try await eventually(seen: { window.text }) {
            let text = window.text
            let parts = ["Lunch on Friday", "Ada Fernsby", "To: Sam Tester", "Cc: Bruno Quill", "Are we still on for lunch", "Bruno Quill", "To: Ada Fernsby, Sam Tester"]
            var rest = text[(text.range(of: "ada@example.com")?.lowerBound ?? text.endIndex)...]
            return parts.allSatisfy(text.contains) && ["To: Sam Tester", "Are we still on", "bruno@example.com"].allSatisfy {
                guard let found = rest.range(of: $0) else { return false }
                rest = rest[found.upperBound...]
                return true
            }
        }
        let mails = webViews(in: window.window)
        #expect(mails.map { $0.accessibilityIdentifier() } == ["message-body-m-lunch-2"])
        try await delivered(root)
    }

    /// What quick presses of an arrow key pass neither opens nor is marked read, however many they are (decision 0199).
    @Test func whatTheArrowKeysPassStaysClosedAndUnread() async throws {
        defer { cleanUp() }
        let root = launch("signed-in")
        var waits: [CheckedContinuation<Void, Never>] = []
        let pane = ReadingPaneModel(mail: root.mail) { await withCheckedContinuation { waits.append($0) } }
        let (window, list) = try await inbox(root, pane: pane)
        defer { close(window) }

        list.selectRowIndexes([0], byExtendingSelection: false)
        try await eventually { waits.count == 1 }
        for row in 1..<Self.fixture.count {
            window.window.sendEvent(try keyPress(125))
            #expect(list.selectedRow == row)
            try await eventually { waits.count == row + 1 }
        }
        #expect(pane.thread == nil)
        for wait in waits { wait.resume() }

        try await eventually { pane.thread != nil }
        #expect(pane.thread?.threadID == "t-receipt")
        try await eventually { unread(root) == ["t-lunch"] }
        try await delivered(root)
        #expect(unread(root) == ["t-lunch"])
    }

    /// The wait the app itself has: a conversation passed sooner than that doesn't open, and one that stays does.
    @Test func aConversationOpensOnceItStaysSelected() async throws {
        defer { cleanUp() }
        let root = launch("signed-in")
        await root.session.auth.start()
        await root.mail.refresh()
        let pane = ReadingPaneModel(mail: root.mail)

        let passed = Task { await pane.follow(["t-lunch"]) }
        await Task.yield()
        passed.cancel()
        await passed.value
        #expect(pane.thread == nil)

        await pane.follow(["t-news"])
        let news = try #require(pane.thread)
        #expect(news.threadID == "t-news")
        // Selected again, as when a passing press comes back, it is still the same one.
        await pane.follow(["t-news"])
        #expect(pane.thread === news)
    }

    /// As Apple Mail does, the pane says how many conversations are selected, or that none is.
    @Test func severalSelectedOrNoneSaysSo() async throws {
        defer { cleanUp() }
        let root = launch("signed-in")
        await root.session.auth.start()
        await root.mail.refresh()
        let pane = ReadingPaneModel(mail: root.mail)
        for (selection, words) in [
            (["t-garden"], "the tulip bulbs arrive next week"), (["t-garden", "t-news"], "2 Conversations Selected"),
            ([], "No Conversation Selected"),
        ] as [(Set<String>, String)] {
            let window = TestWindow(ReadingPane(pane: pane, auth: root.session.auth, mail: root.mail, selection: selection))
            defer { close(window) }
            try await eventually(seen: { window.text }) { window.text.contains(words) }
            try await eventually { (pane.thread == nil) == (selection.count != 1) }
            #expect(selection.count == 1 || window.text == words)
        }
        #expect(unread(root) == ["t-lunch", "t-receipt"])
    }

    // MARK: Read and unread

    /// Decision 0164: a conversation made unread while it is open stays so, its messages that were read before it opened
    /// too, until it is next opened.
    @Test func anOpenConversationMadeUnreadStaysUnread() async throws {
        defer { cleanUp() }
        let root = launch("signed-in")
        let pane = ReadingPaneModel(mail: root.mail)
        let front = Front()
        let (window, list) = try await inbox(root, pane: pane, front: front)
        defer { close(window) }
        list.selectRowIndexes([0], byExtendingSelection: false)
        try await eventually { unread(root) == ["t-receipt"] }
        try await delivered(root)
        // No sync goes on after this one, which fails: one would bring Gmail's labels, where nothing is unread again.
        FakeGmailServer.serve(.offline)
        await root.mail.refresh()

        let store = root.mail.store
        let opened = try #require(pane.thread)
        try store.apply(SyncBatch(messages: opened.messages.map { item in
            var message = item.message
            message.labelIDs.insert(PillarStore.Label.unreadID)
            return message
        }))
        try await eventually { unread(root) == ["t-lunch", "t-receipt"] }
        // Also once the window has been behind another.
        front.isInFront = false
        try await Task.sleep(for: .milliseconds(100))
        front.isInFront = true
        // Long enough for a mark that shouldn't come to have come.
        try await Task.sleep(for: .milliseconds(300))
        #expect(unread(root) == ["t-lunch", "t-receipt"])
        #expect(pane.thread === opened)

        // One row further down, under the note that the sync failed.
        list.selectRowIndexes([2], byExtendingSelection: false)
        try await eventually { pane.thread?.threadID == "t-alias" }
        list.selectRowIndexes([1], byExtendingSelection: false)
        try await eventually { unread(root) == ["t-receipt"] }
        FakeGmailServer.serve(.fixture)
        await root.mail.refresh()
        try await delivered(root)
    }

    /// Mail that a sync brings into the conversation left open isn't seen while another window or app is in front.
    @Test func nothingIsMarkedReadBehindAnotherWindow() async throws {
        defer { cleanUp() }
        let root = launch("signed-in")
        let pane = ReadingPaneModel(mail: root.mail)
        let front = Front()
        front.isInFront = false
        let (window, list) = try await inbox(root, pane: pane, front: front)
        defer { close(window) }
        list.selectRowIndexes([0], byExtendingSelection: false)
        try await eventually { pane.thread != nil }
        // Long enough for a mark that shouldn't come to have come.
        try await Task.sleep(for: .milliseconds(300))
        #expect(unread(root) == ["t-lunch", "t-receipt"])

        front.isInFront = true
        try await eventually { unread(root) == ["t-receipt"] }
        try await delivered(root)
    }

    // MARK: Attachments

    /// The mail with the app's own attachment cache, in the test's folder, and its fetch of a conversation out of the inbox, on
    /// the fake Gmail. A test host's launch has neither. The store is in memory, as `launch` says.
    private func syncedMail(_ root: AppRoot) async throws -> MailModel {
        await root.session.auth.start()
        let client = GmailClient(tokens: root.session, baseURL: FakeGmailServer.baseURL, session: FakeGmailServer.start(.fixture))
        let store = try MailStore.inMemory()
        let attachments = try AttachmentCaches.live(store: store, client: client, folder: folder)
        let syncer = SyncEngine(
            client: client, store: store, attachments: attachments, accountID: { root.session.auth.mailAccountID })
        let mail = MailModel(
            store: store, syncer: syncer, attachments: attachments, sender: FakeMailSender(), drafts: .temporary(),
            threadFetcher: ThreadFetcher(client: client, store: store))
        await mail.refresh()
        #expect(mail.threads.map(\.id) == Self.fixture)
        return mail
    }

    /// The attachments are listed under their message, each with a button that opens it and one that saves it. Showing them
    /// fetches none. Opened, one's bytes come through the cache, once, in a file of its name.
    ///
    /// Not by a press: that opens Quick Look's panel, which never closes in an app that isn't in front, as the tests' app.
    @Test func anAttachmentComesThroughTheCacheOnceItIsOpened() async throws {
        defer { cleanUp() }
        let root = launch("signed-in"), mail = try await syncedMail(root)
        let pane = ReadingPaneModel(mail: mail)
        let window = TestWindow(ReadingPane(pane: pane, auth: root.session.auth, mail: mail, selection: ["t-receipt"]))
        try await eventually(seen: { window.text }) { window.text.contains("voucher.png") }
        #expect(window.text.contains("receipt.txt"))
        for part in [1, 2] {
            #expect(window.isEnabled("attachment-m-receipt-1-\(part)") == true)
            #expect(window.isEnabled("attachment-save-m-receipt-1-\(part)") == true)
        }
        close(window)
        #expect(!FakeGmailServer.attachmentRequests.contains("m-receipt-1"))

        let thread = try #require(pane.thread)
        let message = try #require(thread.messages.first)
        let voucher = try #require(MessageContent(message).attachments.last)
        for _ in 1...2 {
            await thread.opener.open(voucher)
            let file = try #require(thread.opener.preview?.url)
            #expect(file.lastPathComponent == "voucher.png")
            #expect(try Data(contentsOf: file) == FakeGmailServer.logo)
            #expect(FakeGmailServer.attachmentRequests.filter { $0 == "m-receipt-1" }.count == 1)
            // Gatekeeper's mark, which the sandbox puts on what the app writes too. `AttachmentOpenerTests` has the app's own.
            #expect(try file.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties?.isEmpty == false)
            thread.opener.preview = nil
        }
    }

    /// The save panel starts with the attachment's name, its type in sight, and no folder that the name chose.
    @Test func theSavePanelStartsWithTheNameAlone() {
        let row = AttachmentRow.rows(messageID: "m", parts: [
            MessagePart(partID: "1", mimeType: "application/octet-stream", filename: "../../Library/~/photo.jpg.command", attachmentID: "a", size: 1),
        ])[0]
        let panel = AttachmentSavePanel.make(row.filename), plain = NSSavePanel()
        #expect(panel.nameFieldStringValue == row.filename && !row.filename.contains("/"), "\(row.filename)")
        #expect(panel.directoryURL == plain.directoryURL)
        #expect(!panel.isExtensionHidden)
    }

    // MARK: Links, keys and what isn't there

    /// A click on a link in a mail goes to the browser.
    @Test func aClickedLinkLeavesTheApp() async throws {
        defer { cleanUp() }
        let root = launch("signed-in")
        await root.session.auth.start()
        await root.mail.refresh()
        var opened: [URL] = []
        let pane = ReadingPaneModel(mail: root.mail)
        let window = TestWindow(ReadingPane(
            pane: pane, auth: root.session.auth, mail: root.mail, selection: ["t-news"], openLink: { opened.append($0) }))
        defer { close(window) }
        try await eventually { webViews(in: window.window).first.map { $0.bounds.height > 300 && !$0.isLoading } == true }
        let mail = try #require(webViews(in: window.window).first)
        let value = try await mail.evaluateJavaScript("""
            (() => { const box = document.querySelector('a').getBoundingClientRect(); return [box.x + 5, box.y + box.height / 2] })()
            """, in: nil, contentWorld: .defaultClient)
        let place = try #require(value as? [Double])
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try #require(NSEvent.mouseEvent(
                with: type, location: mail.convert(CGPoint(x: place[0], y: place[1]), to: nil), modifierFlags: [], timestamp: 0,
                windowNumber: window.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            if type == .leftMouseDown { mail.mouseDown(with: event) } else { mail.mouseUp(with: event) }
        }
        try await eventually { !opened.isEmpty }
        #expect(opened == [URL(string: "https://www.example.com/fair")])
    }

    /// Space and Shift-Space scroll the mail a page at a time, from the list and from the mail, and the arrows stay with the list.
    @Test func spaceScrollsTheMail() async throws {
        defer { cleanUp() }
        let root = launch("signed-in")
        await root.session.auth.start()
        await root.mail.refresh()
        try root.mail.store.apply(SyncBatch(
            messages: [made("m-long", thread: "t-long", minutesAgo: 1, subject: "A long letter")],
            bodyParts: ["m-long": [html((1...80).map { "<p>Paragraph \($0) of a long letter.</p>" }.joined())]]))
        let pane = ReadingPaneModel(mail: root.mail)
        let window = TestWindow(MailView(auth: root.session.auth, mail: root.mail, pane: pane))
        defer { close(window) }
        try await eventually { window.lists.contains(Self.fixture.count + 1) }
        let list = try #require(window.tables.last)
        list.selectRowIndexes([0], byExtendingSelection: false)
        try await eventually { webViews(in: window.window).first.map { $0.bounds.height > 2000 } == true }
        let mail = try #require(webViews(in: window.window).first)
        let clip = try #require(mail.enclosingScrollView?.contentView)
        func scrolled() -> CGFloat { clip.bounds.minY }
        let start = scrolled(), page = clip.bounds.height

        for responder in [list, mail] {
            #expect(window.window.makeFirstResponder(responder))
            window.window.sendEvent(try keyPress(49))
            try await eventually(seen: { "\(scrolled()) from \(start)" }) { scrolled() > start + page / 2 }
            #expect(scrolled() < start + page)
            window.window.sendEvent(try keyPress(49, .maskShift))
            try await eventually(seen: { "\(scrolled()) from \(start)" }) { scrolled() == start }
        }
        // In the mail, the other keys that scroll do too.
        let end = (clip.documentView?.frame.height ?? 0) - page
        for (key, place) in [(119, end), (115, start), (121, start + page / 2), (116, start)] as [(CGKeyCode, CGFloat)] {
            window.window.sendEvent(try keyPress(key))
            try await eventually(seen: { "\(scrolled()) after \(key), not \(place)" }) {
                key == 121 ? scrolled() > place : abs(scrolled() - place) < 1
            }
        }
        #expect(list.selectedRow == 0)
        try await delivered(root)
    }

    /// Out of the store's reach and offline, a conversation shows the iPhone's own words for it and its way to try again.
    @Test func aConversationOutOfReachSaysWhy() async throws {
        defer { cleanUp() }
        let root = launch("signed-in"), mail = try await syncedMail(root)
        FakeGmailServer.serve(.offline)
        let pane = ReadingPaneModel(mail: mail)
        // As a search result opens, out of the inbox. The Mac has no search yet.
        pane.open(ThreadRoute(threadID: "t-pottery", fromSearch: true))
        let window = TestWindow(ReadingPane(pane: pane, auth: root.session.auth, mail: mail, selection: ["t-pottery"]))
        defer { close(window) }

        try await eventually(seen: { window.text }) {
            window.text.contains("This conversation isn't on this Mac, and Gmail can't be reached.")
        }
        #expect(window.text.contains("Conversation Couldn't Load"))

        FakeGmailServer.serve(.fixture)
        #expect(window.press("thread-retry"))
        try await eventually(seen: { window.text }) { window.text.contains("The pottery class moves to Thursday at six.") }
    }

    /// Decision 0162 in the app: a mail read a moment ago has its page kept, and a sign-out drops it.
    @Test func aSignOutDropsThePagesOfTheMailsReadLast() async throws {
        defer { cleanUp() }
        let root = launch("signed-in")
        let pane = ReadingPaneModel(mail: root.mail)
        let kept = PillarMacApp.makeKeptPages(for: root.mail)
        let (window, list) = try await inbox(root, pane: pane, kept: kept)
        defer { close(window) }
        list.selectRowIndexes([0], byExtendingSelection: false)
        try await eventually { webViews(in: window.window).first.map { $0.bounds.height > 50 && !$0.isLoading } == true }
        try await delivered(root)
        list.selectRowIndexes([1], byExtendingSelection: false)
        try await eventually { kept.messageIDs == ["m-lunch-2"] }

        await root.session.auth.signOut()

        #expect(kept.messageIDs.isEmpty)
    }

    // MARK: Captures

    /// The window with each kind of mail open.
    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua])
    func capturesOfTheReadingPane(appearance: NSAppearance.Name) async throws {
        defer { cleanUp() }
        let root = launch("signed-in"), mail = try await syncedMail(root)
        let suffix = appearance == .aqua ? "light" : "dark"
        for (row, name) in [(2, "html"), (3, "plain-text"), (4, "attachments")] {
            let pane = ReadingPaneModel(mail: mail)
            try await captureWithMails(
                MailView(auth: root.session.auth, mail: mail, pane: pane).environment(\.appearsActive, true),
                named: "reading-\(name)-\(suffix)", size: CGSize(width: 1100, height: 720), appearance: appearance,
                mails: name == "html" ? 1 : 0
            ) { content in
                guard let list = tables(in: content).last, list.numberOfRows == Self.fixture.count else { return false }
                if list.selectedRow != row {
                    list.window?.makeFirstResponder(list)
                    list.selectRowIndexes([row], byExtendingSelection: false)
                }
                return pane.thread != nil && mail.threads[row].isUnread == false
            }
        }
        // A third message, so that a conversation has three. In the pane alone, and as behind another window, since a sync or a
        // mark brings Gmail's copy, which doesn't have it.
        try await delivered(root, mail)
        try mail.store.apply(SyncBatch(
            messages: [made("m-lunch-3", thread: "t-lunch", minutesAgo: 2, subject: "Re: Lunch on Friday")],
            bodyParts: ["m-lunch-3": [plain("Perfect, 12:15 it is. See you both there.\n\nAda")]]))
        let pane = ReadingPaneModel(mail: mail)
        try await captureWithMails(
            ReadingPane(pane: pane, auth: root.session.auth, mail: mail, selection: ["t-lunch"])
                .environment(\.appearsActive, false),
            named: "reading-three-messages-\(suffix)", size: CGSize(width: 620, height: 560), appearance: appearance, mails: 1
        ) { _ in pane.thread?.messages.count == 3 }
    }

    private func made(_ id: String, thread: String, minutesAgo: Double, subject: String) -> Message {
        Message(
            id: id, threadID: thread, internalDate: .now - minutesAgo * 60, labelIDs: [PillarStore.Label.inboxID], snippet: "Made up",
            headers: MessageHeaders(
                subject: subject, from: EmailAddress(name: "Ada Fernsby", address: "ada@example.com"),
                to: [EmailAddress(name: "Sam Tester", address: "sam@example.com")]))
    }

    private func html(_ text: String) -> MessagePart {
        MessagePart(partID: "1", mimeType: "text/html", text: text, size: text.utf8.count)
    }

    private func plain(_ text: String) -> MessagePart {
        MessagePart(partID: "0", mimeType: "text/plain", text: text, size: text.utf8.count)
    }

    /// A press of a key by its code, as a keyboard sends it: 125 is the down arrow, 49 Space, 121 and 116 Page Down and
    /// Page Up, 119 End and 115 Home.
    private func keyPress(_ code: CGKeyCode, _ flags: CGEventFlags = []) throws -> NSEvent {
        let event = try #require(CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true))
        event.flags = flags
        return try #require(NSEvent(cgEvent: event))
    }

    private func webViews(in window: NSWindow) -> [WKWebView] { window.contentView.map(mailWebViews) ?? [] }
}
