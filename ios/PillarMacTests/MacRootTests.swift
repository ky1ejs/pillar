import AppKit
import MailFeature
import PillarAuth
import PillarRoot
import PillarStore
import PillarSync
import SwiftUI
import Testing
@testable import PillarMac

/// The app from its launch arguments to its window: the root as the Mac app builds it, on the fakes, under the window's own
/// view, which starts the sign-in and the first sync itself.
///
/// The fake Gmail is one for the process, so every test that starts it belongs in this suite.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct MacRootTests {
    /// The fixture's inbox, newest first.
    static let fixture = ["t-lunch", "t-alias", "t-news", "t-garden", "t-receipt"]

    /// Where a launch here keeps files, a folder for each test.
    private let folder = FileManager.default.temporaryDirectory.appending(path: "MacRoot-\(UUID().uuidString)")

    /// A launch on the fakes, as a test host's: its mail is in memory, since with a store on disk the launch waits on the
    /// search index's fill, and the run fails on that priority inversion (PILLAR-383). A test host's Gmail is offline, so this
    /// serves the fixture that a launch by hand gets.
    private func launch(_ auth: String) -> AppRoot {
        let root = PillarMacApp.makeRoot(
            arguments: ["--pillar-fake-auth=\(auth)"], info: [:], environment: ProcessInfo.processInfo.environment,
            platform: .mac(makeGoogle: { _ in
                Issue.record("A launch on fakes built the Google client")
                return FakeGoogleSignInClient()
            }, makeSecrets: { _, _ in
                Issue.record("A launch on fakes opened the Keychain")
                return InMemorySecretStore()
            }, folders: {
                Issue.record("A launch on fakes asked for the app's own folders")
                return AppFolders(store: nil, draft: nil, attachments: nil, remoteImages: nil)
            }))
        FakeGmailServer.serve(.fixture)
        return root
    }

    private func cleanUp() {
        FakeGmailServer.serve(.offline)
        try? FileManager.default.removeItem(at: folder)
    }

    /// Without this, the app that hosts these tests would run on a local config's Google and Keychain.
    @Test func thisProcessIsATestHost() {
        #expect(AppEnvironment.isTestHost(ProcessInfo.processInfo.environment))
    }

    @Test func aLaunchSignedInListsTheFixtureInboxInItsWindow() async throws {
        defer { cleanUp() }
        let root = launch("signed-in")
        let window = TestWindow(MainWindowView(session: root.session, mail: root.mail))
        defer { window.close() }

        try await eventually { try root.mail.store.hasSynced() && window.lists.contains(Self.fixture.count) }

        #expect(root.session.auth.state == .signedIn)
        #expect(root.mail.threads.map(\.id) == Self.fixture)
        // The rows are drawn in the model's order, by what VoiceOver reads of each.
        let inbox = try #require(window.tables.last)
        try await eventually { try window.labels(ofRowsIn: inbox).allSatisfy { !$0.isEmpty } }
        let labels = try window.labels(ofRowsIn: inbox)
        #expect(zip(labels, root.mail.threads).allSatisfy { $0.contains($1.subject) }, "\(labels)")
        #expect(root.mail.threads.filter(\.isUnread).map(\.id) == ["t-lunch", "t-receipt"])
        #expect(root.mail.syncNote == nil)
        // The sidebar's one mailbox, and the inbox.
        #expect(window.lists == [1, Self.fixture.count])
    }

    @Test func theSignInButtonReachesTheSameInbox() async throws {
        defer { cleanUp() }
        let root = launch("signed-out")
        let window = TestWindow(MainWindowView(session: root.session, mail: root.mail))
        defer { window.close() }
        try await eventually { root.session.auth.state == .signedOut(nil) }
        #expect(window.lists.isEmpty && root.mail.threads.isEmpty)

        // Return presses the window's default button, and there is only that one.
        try await eventually { try window.pressReturn() }
        try await eventually { try root.mail.store.hasSynced() && window.lists.contains(Self.fixture.count) }

        #expect(root.session.auth.state == .signedIn)
        #expect(root.mail.threads.map(\.id) == Self.fixture)
    }

    /// A click beside the sidebar's row, or a Command-click on it, takes the list's selection away.
    @Test func theInboxStaysSelectedInTheSidebar() async throws {
        defer { cleanUp() }
        let root = launch("signed-in")
        let window = TestWindow(MainWindowView(session: root.session, mail: root.mail))
        defer { window.close() }
        try await eventually { window.tables.first?.selectedRow == 0 && window.lists.count == 2 }
        let sidebar = try #require(window.tables.first)

        sidebar.deselectAll(nil)
        #expect(sidebar.selectedRow == -1)

        try await eventually { sidebar.selectedRow == 0 }
    }

    /// With both dividers pulled as far as they go, then the window made as small as it gets.
    @Test func theReadingPaneKeepsRoomInTheSmallestWindow() async throws {
        defer { cleanUp() }
        let root = launch("signed-in")
        let window = TestWindow(MainWindowView(session: root.session, mail: root.mail))
        defer { window.close() }
        try await eventually { window.columns?.arrangedSubviews.count == 3 }
        let columns = try #require(window.columns)
        func pullDividers() { for divider in [0, 1] { columns.setPosition(1000, ofDividerAt: divider) } }

        pullDividers()
        window.resize(to: MainWindowView.minimumSize)
        #expect(columns.arrangedSubviews[2].frame.width >= 300)
        pullDividers()
        #expect(columns.arrangedSubviews[2].frame.width >= 300)
        #expect(columns.frame.width == MainWindowView.minimumSize.width)
    }

    /// No Google, no service and no Keychain: a build with no settings has nothing to call them with.
    @Test func aBuildWithNoConfigSaysSoAndReachesNothing() async throws {
        defer { cleanUp() }
        var asked: [String] = []
        let root = PillarMacApp.makeRoot(
            arguments: [], info: [:], environment: [:],
            platform: .mac(
                makeGoogle: { _ in asked.append("Google"); return FakeGoogleSignInClient() },
                makeSecrets: { _, _ in asked.append("Keychain"); return InMemorySecretStore() },
                folders: { files }, fakeFolderParent: { asked.append("fake folder"); return nil }))
        let window = TestWindow(MainWindowView(session: root.session, mail: root.mail))
        defer { window.close() }

        try await eventually { root.session.auth.state != .starting }

        #expect(root.session.auth.state == .notConfigured(.missing(setting: AppConfig.Setting.clientID)))
        #expect(RootScreen(auth: root.session.auth, mail: root.mail) == .signIn)
        // The button is there and does nothing.
        #expect(try !window.pressReturn())
        #expect(asked == [])
        #expect(root.mail.lastFailureDiagnostic == nil, "It synced")
    }

    /// Its Keychain items have the Mac's own name, and its files are where the Mac app says. The store is in memory, as above.
    @Test func aConfiguredBuildUsesTheMacsKeychainItemsAndFolders() {
        defer { cleanUp() }
        var stores: [[String?]] = []
        let root = PillarMacApp.makeRoot(
            arguments: [], info: configuredInfo, environment: [:],
            platform: .mac(
                makeGoogle: { _ in FakeGoogleSignInClient() },
                makeSecrets: { stores.append([$0, $1]); return InMemorySecretStore() }, folders: { files }))
        #expect(stores == [["dev.kylejs.pillar.mac.auth", nil]])
        root.mail.drafts.save(Draft(id: UUID(), to: "ada@example.com"))
        for file in ["Draft.json", "Attachments"] {
            #expect(FileManager.default.fileExists(atPath: folder.appending(path: file).path), "\(file)")
        }
        #expect(root.mail.remoteImageCache != nil)
    }

    @Test func signOutErasesTheMailAndGoesBackToTheSignInScreen() async throws {
        defer { cleanUp() }
        let root = launch("signed-in")
        let window = TestWindow(MainWindowView(session: root.session, mail: root.mail))
        defer { window.close() }
        try await eventually { try root.mail.store.hasSynced() && !window.lists.isEmpty }
        root.mail.drafts.save(Draft(id: UUID(), to: "ada@example.com"))

        await root.session.auth.signOut()

        #expect(root.session.auth.state == .signedOut(nil))
        #expect(root.mail.threads.isEmpty)
        #expect(try root.mail.store.historyID() == nil)
        #expect(root.mail.drafts.load(in: root.mail.store) == nil)
        try await eventually { window.lists.isEmpty }
    }

    /// The sign-in screen and the inbox, in each appearance, at the window's first size and its smallest.
    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua], [CGSize(width: 1100, height: 720), MainWindowView.minimumSize])
    func captures(appearance: NSAppearance.Name, size: CGSize) async throws {
        defer { cleanUp() }
        let suffix = (size == MainWindowView.minimumSize ? "smallest-" : "") + (appearance == .aqua ? "light" : "dark")
        for (auth, name) in [("signed-out", "sign-in"), ("signed-in", "inbox")] {
            let root = launch(auth)
            await root.session.auth.start()
            if auth == "signed-in" { await root.mail.refresh() }
            try await eventually { auth == "signed-out" || !root.mail.threads.isEmpty }
            // As in the window someone uses: a button in one that isn't in front is grey.
            let window = MainWindowView(session: root.session, mail: root.mail).environment(\.appearsActive, true)
            try capture(
                window, named: "\(name)-\(suffix)", size: size,
                appearance: appearance)
        }
    }

    /// The inbox with its first conversation selected, which is unread, as in the window in front: the row is on the accent
    /// colour, and its dot is white.
    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua])
    func theUnreadDotIsWhiteOnTheSelectedRow(appearance: NSAppearance.Name) async throws {
        defer { cleanUp() }
        let root = launch("signed-in")
        await root.session.auth.start()
        await root.mail.refresh()
        try await eventually { root.mail.threads.first?.isUnread == true }
        var cell = CGRect.zero
        let image = try capture(
            MainWindowView(session: root.session, mail: root.mail),
            named: "inbox-selected-" + (appearance == .aqua ? "light" : "dark"), size: CGSize(width: 1100, height: 720),
            appearance: appearance, inFront: true
        ) { host in
            let inbox = try #require(tables(in: host).last)
            inbox.window?.makeFirstResponder(inbox)
            inbox.selectRowIndexes([0], byExtendingSelection: false)
            cell = host.convert(inbox.frameOfCell(atColumn: 0, row: 0), from: inbox)
        }
        // The dot is 8 points wide, at the leading edge of the cell and near its top.
        func isWhite(x: Int, y: Int) -> Bool {
            var pixel = [Int](repeating: 0, count: 4)
            image.getPixel(&pixel, atX: x, y: y)
            return pixel.prefix(3).allSatisfy { $0 > 242 }
        }
        let whites = (0..<80).filter { isWhite(x: Int(cell.minX + 4) * 2, y: Int(cell.minY) * 2 + $0) }
        #expect((12...16).contains(whites.count), "\(whites) of the 80 pixels down the dot's middle are white")
    }

    private var files: AppFolders {
        AppFolders(
            store: nil, draft: folder.appending(path: "Draft.json"), attachments: folder.appending(path: "Attachments"),
            remoteImages: folder.appending(path: "RemoteImages"))
    }

    private func eventually(_ condition: () throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while try !condition() {
            try #require(ContinuousClock.now < deadline, "It didn't happen in 20 s")
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

/// A view in a window of its own that isn't on screen.
@MainActor
private final class TestWindow {
    private let window: NSWindow

    init(_ view: some View) {
        window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 1100, height: 720), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view)
        window.layoutIfNeeded()
    }

    func close() { window.close() }

    /// The window's lists, from the leading edge.
    var tables: [NSTableView] { PillarMacTests.tables(in: window.contentView ?? NSView()) }

    /// How many rows each list has.
    var lists: [Int] { tables.map(\.numberOfRows) }

    /// The view that lays out the columns.
    var columns: NSSplitView? {
        func split(in view: NSView) -> NSSplitView? {
            (view as? NSSplitView) ?? view.subviews.lazy.compactMap(split).first
        }
        return window.contentView.flatMap(split)
    }

    /// What VoiceOver reads of each row of `table`. SwiftUI makes that only once something asks for it, as VoiceOver does by
    /// setting `AXEnhancedUserInterface`, and its elements answer without declaring `NSAccessibilityProtocol`.
    func labels(ofRowsIn table: NSTableView) throws -> [String] {
        func ask(_ asks: Bool) {
            NSApplication.shared.perform(
                NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: asks, with: "AXEnhancedUserInterface")
        }
        func value(_ key: String, of object: NSObject) -> Any? {
            object.responds(to: NSSelectorFromString(key)) ? object.value(forKey: key) : nil
        }
        func label(_ object: NSObject) -> String {
            let children = value("accessibilityChildren", of: object) as? [NSObject] ?? []
            return ([value("accessibilityLabel", of: object) as? String ?? ""] + children.map(label)).joined(separator: " ")
        }
        ask(true)
        defer { ask(false) }
        return try (0..<table.numberOfRows).map {
            label(try #require(table.rowView(atRow: $0, makeIfNecessary: true))).trimmingCharacters(in: .whitespaces)
        }
    }

    func resize(to size: CGSize) {
        window.setContentSize(size)
        window.layoutIfNeeded()
    }

    /// Whether something in the window took a press of the Return key.
    func pressReturn() throws -> Bool {
        let event = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
            characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        return window.performKeyEquivalent(with: event)
    }
}
