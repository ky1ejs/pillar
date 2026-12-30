import AppKit
import PillarAuth
import PillarService
import PillarStore
import PillarSync
import PillarUI
import SwiftUI
import Testing
@testable import MailFeature

/// The mail views both apps show, in a window on the Mac, by what VoiceOver has of them: the same strings as on the
/// iPhone, which `ios/PillarTests/Mail/InboxRowAccessibilityTests.swift` and the UI tests read.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(10)))
struct MailViewsTests {
    @Test func aRowIsOneElementWithItsWholeLabel() async throws {
        let mail = MailModel(store: try Cached.store(), syncer: ScriptedSyncer())
        let dates = mail.threads.map { MessageText.listDate($0.lastMessageDate) }

        let unread = try await elements(of: InboxRow(thread: mail.threads[0])) { !$0.isEmpty }
        let read = try await elements(of: InboxRow(thread: mail.threads[1])) { !$0.isEmpty }

        #expect(unread == [
            Element(id: "", label: "Ada Fernsby, Bruno Quill, 2, \(dates[0]), Lunch on Friday, Snippet of m2", value: "Unread"),
        ])
        #expect(read == [
            Element(id: "", label: "Ada Fernsby, \(dates[1]), Garden club minutes, Snippet of m3", value: ""),
        ])
    }

    /// The unread dot is the accent colour, as is the row a Mac list draws selected in the window in front, so it is white
    /// there. In another window that row is grey, and the dot stays as it is. By what a real list draws.
    @Test(arguments: [true, false])
    func theUnreadDotShowsOnASelectedRow(inFront: Bool) async throws {
        let thread = MailModel(store: try Cached.store(), syncer: ScriptedSyncer()).threads[0]
        let window = ListWindow(
            contentRect: CGRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.inFront = inFront
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: TwoRows(thread: thread))
        window.contentView = host
        window.layoutIfNeeded()
        func table(in view: NSView) -> NSTableView? {
            (view as? NSTableView) ?? view.subviews.lazy.compactMap(table).first
        }
        /// The colour in the middle of a row's dot, which is 8 points wide, 6 below the row's top and 4 more below the
        /// cell's, or the colour beside it.
        func dot(_ row: Int, x: CGFloat = 4) throws -> NSColor {
            let image = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: image)
            let scale = CGFloat(image.pixelsWide) / host.bounds.width
            let list = try #require(table(in: host))
            let cell = host.convert(list.frameOfCell(atColumn: 0, row: row), from: list)
            return try #require(image.colorAt(x: Int((cell.minX + x) * scale), y: Int((cell.minY + 14) * scale)))
        }
        func isWhite(_ colour: NSColor) -> Bool {
            min(colour.redComponent, colour.greenComponent, colour.blueComponent) > 0.95
        }
        try await waitForMail("the list's rows") { table(in: host)?.numberOfRows == 2 }
        let list = try #require(table(in: host))
        // The rows get their heights, and so their places, after the list has them.
        try await waitForMail("the dots") { try dot(0) == dot(1) && dot(0) != dot(0, x: 11) }
        let accent = try dot(0)
        #expect(!isWhite(accent))

        window.makeFirstResponder(list)
        list.selectRowIndexes([1], byExtendingSelection: false)
        try await waitForMail("the list to draw the row selected", seen: {
            let row = list.rowView(atRow: 1, makeIfNecessary: false)
            return "Selected \(list.selectedRowIndexes.map(\.self)), \(row.map { "\($0.isSelected) \($0.isEmphasized)" } ?? "no row")."
        }) {
            list.rowView(atRow: 1, makeIfNecessary: false).map { $0.isSelected && $0.isEmphasized == inFront } == true
        }

        if inFront {
            try await waitForMail("a white dot", seen: { "It is \((try? dot(1)).map(String.init(describing:)) ?? "nowhere")." }) {
                try isWhite(dot(1))
            }
        } else {
            #expect(try dot(1) == accent)
        }
        #expect(try dot(0) == accent)

        list.deselectAll(nil)
        try await waitForMail("the accent colour again") { try dot(1) == accent }
    }

    /// With nothing else on the row: a modifier can change what the list tells the views in it.
    private struct TwoRows: View {
        let thread: InboxThread
        @State private var selection: Int?

        var body: some View {
            List(selection: $selection) {
                ForEach([0, 1], id: \.self) { _ in InboxRow(thread: thread) }
            }
        }
    }

    /// Draws as the window in front does, or as one behind it, though the tests' process is never the one in front. AppKit
    /// asks a window's `hasKeyAppearance`, which it doesn't declare, before it draws a selected row on the accent colour.
    private final class ListWindow: NSWindow {
        var inFront = false
        override var isKeyWindow: Bool { inFront }
        @objc(hasKeyAppearance) var drawsAsKey: Bool { inFront }
    }

    /// What stands in for the rows, by the identifiers the iPhone's UI tests look for.
    @Test func anInboxWithNoRowsSaysWhy() async throws {
        func shown(_ mail: MailModel, grants: Bool = true) async throws -> [String] {
            let placeholder = InboxPlaceholder(mail: mail, onGrantAccess: grants ? {} : nil)
            return try await elements(of: placeholder) { !$0.isEmpty }.map(\.id).filter { !$0.isEmpty }
        }
        #expect(try await shown(MailModel(store: .inMemory(), syncer: ScriptedSyncer())).contains("inbox-first-sync"))

        let synced = try MailStore.inMemory()
        try synced.apply(SyncBatch(historyID: "100"))
        #expect(try await shown(MailModel(store: synced, syncer: ScriptedSyncer())).contains("inbox-empty"))

        let refused = MailModel(store: try .inMemory(), syncer: ScriptedSyncer { throw GmailRefusals.scopeMissing })
        await refused.refresh()
        #expect(try await shown(refused) == ["inbox-failed", "inbox-grant-access", "inbox-retry"])
        #expect(try await shown(refused, grants: false) == ["inbox-failed", "inbox-retry"])

        let offline = MailModel(store: try .inMemory(), syncer: ScriptedSyncer { throw URLError(.notConnectedToInternet) })
        await offline.refresh()
        #expect(try await shown(offline) == ["inbox-failed", "inbox-retry"])

        let cached = MailModel(store: try Cached.store(), syncer: ScriptedSyncer())
        #expect(try await elements(of: VStack { InboxPlaceholder(mail: cached, onGrantAccess: {}); Text("end") }) {
            !$0.isEmpty
        }.map(\.value) == ["end"])
    }

    @Test func aFailedSyncOverMailIsANoteWithTheButtonThatHelps() async throws {
        func shown(offers: Bool) async throws -> [Element] {
            try await elements(of: VStack {
                InboxSyncNote(note: "Gmail refused.", offersGmailAccess: offers, onGrantAccess: {})
            }) { !$0.isEmpty }
        }
        #expect(try await shown(offers: true).map(\.id) == ["inbox-sync-error", "inbox-grant-access"])
        let alone = try await shown(offers: false)
        #expect(alone.map(\.id) == ["inbox-sync-error"] && alone.map(\.value) == ["Gmail refused."])
    }

    @Test func theSearchResultsHaveTheirSwitchAndList() async throws {
        let mail = MailModel(store: try Cached.store(), syncer: ScriptedSyncer())
        mail.search.text = "fernsby"
        try await waitForMail("the search's results") { mail.search.phase == .results }

        let ids = try await elements(of: NavigationStack { SearchResultsView(search: mail.search) }) {
            $0.contains { $0.id == SearchID.results }
        }.map(\.id)

        #expect(ids.contains(SearchID.allMail), "\(ids)")
        #expect(ids.contains(SearchID.results), "\(ids)")
    }

    /// The tests' written-out identifiers are the view's own. Without this, a test that something isn't on screen would
    /// pass on an identifier the view no longer has.
    @Test func theWrittenOutSearchIdentifiersAreTheViews() {
        #expect(MailFeature.SearchID.allMail == SearchID.allMail)
        #expect(MailFeature.SearchID.results == SearchID.results)
        #expect(MailFeature.SearchID.searching == SearchID.searching)
        #expect(MailFeature.SearchID.noResults == SearchID.noResults)
        #expect(MailFeature.SearchID.failed == SearchID.failed)
        #expect(MailFeature.SearchID.askingGmail == SearchID.askingGmail)
        #expect(MailFeature.SearchID.phoneOnly == SearchID.phoneOnly)
        #expect(MailFeature.SearchID.loadMore == SearchID.loadMore)
        #expect(MailFeature.SearchID.row("t-lunch") == SearchID.row("t-lunch"))
    }

    /// Black in a bug report's screenshot (decision 0047). The iPhone also covers the whole screen during a search, so
    /// `MailScreenshotTests` can't tell a row that lost its own mark.
    @Test func aSearchResultIsMarkedAsMail() async throws {
        let mail = MailModel(store: try Cached.store(), syncer: ScriptedSyncer())
        mail.search.text = "fernsby"
        try await waitForMail("the search's results") { mail.search.phase == .results }
        let marks = Marks()
        let redactor = MailRedactor {
            marks.count += 1
            return AnyView(Color.clear)
        }

        _ = try await elements(
            of: NavigationStack { SearchResultsView(search: mail.search) }.environment(\.mailRedactor, redactor)
        ) { _ in marks.count >= 2 }

        #expect(marks.count >= 2, "\(marks.count) marks for two results")
    }

    private final class Marks { var count = 0 }

    @Test func theMenuIsOneButton() async throws {
        let mail = MailModel(store: try Cached.store(), syncer: ScriptedSyncer())
        let auth = AuthModel(
            setup: .configured(google: FakeGoogleSignInClient(), service: FakeMailServiceClient()),
            secrets: InMemorySecretStore(), onSignOut: {})
        await auth.start()
        await auth.signIn()
        let actions = ThreadTriageActions(auth: auth, mail: mail, accountID: try #require(auth.mailAccountID))

        let elements = try await elements(
            of: ThreadTriageMenu(actions: actions, threadID: "t-lunch", messages: []) { _ in }) { !$0.isEmpty }

        #expect(elements.map(\.id) == ["thread-more-actions"])
    }

    private struct Element: Equatable {
        var id: String
        var label: String
        var value: String
    }

    /// The accessibility elements under `view` that have an identifier, a label or a value, once `ready` takes them.
    private func elements(of view: some View, until ready: ([Element]) -> Bool) async throws -> [Element] {
        // SwiftUI makes them only once something asks for them, as VoiceOver does by setting this. By its selector, since
        // the method is deprecated for elements, with nothing in its place for an app's own attribute.
        func askForElements(_ asks: Bool) {
            NSApplication.shared.perform(
                NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: asks, with: "AXEnhancedUserInterface")
        }
        askForElements(true)
        defer { askForElements(false) }
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 400, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: view)
        window.contentView = host
        window.layoutIfNeeded()
        // SwiftUI's own elements answer these without declaring NSAccessibilityProtocol.
        func text(_ key: String, of object: NSObject) -> String {
            guard object.responds(to: NSSelectorFromString(key)) else { return "" }
            return object.value(forKey: key) as? String ?? ""
        }
        func under(_ object: NSObject) -> [Element] {
            guard object.responds(to: NSSelectorFromString("accessibilityChildren")) else { return [] }
            let children = object.value(forKey: "accessibilityChildren") as? [NSObject] ?? []
            return children.flatMap { child in
                [Element(id: text("accessibilityIdentifier", of: child), label: text("accessibilityLabel", of: child),
                         value: text("accessibilityValue", of: child))] + under(child)
            }
            .filter { $0 != Element(id: "", label: "", value: "") }
        }
        try await waitForMail("the view's elements", seen: { "It has \(under(host))." }) { ready(under(host)) }
        return under(host)
    }
}
