import Foundation
import MailFeature
import PillarAuth
import PillarStore
import PillarSync
import PillarUI
import SwiftUI
import Testing
import UIKit
@testable import Pillar

/// The inbox's search on screen (FR-28, FR-29, FR-30), driven as the search UI tests drove it: `InboxView` in a
/// navigation stack with the thread actions, as `MainView` puts it, in a key window of the test host's scene. Text goes
/// into the system search field, the All Mail switch and the rows are activated as VoiceOver activates them, back and
/// the search's close button are the navigation bar's own, and each opened row is the thread `InboxView` pushes for its
/// `ThreadRoute`. The store is in memory; Gmail's search and its thread fetch are fakes that answer as the fake Gmail does.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct SearchResultsViewTests {
    /// Typing finds an inbox thread, its row opens the thread, and back returns to the same results. By default an
    /// archived thread that matches isn't listed (FR-28); with All Mail on it is, and opens (FR-29); and the switch is
    /// off again in the next search session.
    @Test func searchFindsInboxMailAndAllMailAddsArchivedMail() async throws {
        let screen = try await SearchScreen.open()
        defer { screen.close() }
        // The list itself is a container, not an element, so `shows` can't see it: the lunch row stands for it.
        #expect(screen.shows(InboxView.ID.row("t-lunch")), "The inbox doesn't show its lunch row")

        try await screen.search("tulip")
        try await screen.until("the garden thread is found") { screen.shows(SearchID.row("t-garden")) }
        #expect(screen.label(of: SearchID.row("t-garden"))?.contains("Garden club minutes") == true)
        // The inbox's lunch row doesn't match "tulip", so only the inbox list shows it.
        try await screen.until("the results replace the inbox list") { !screen.shows(InboxView.ID.row("t-lunch")) }
        try await screen.open(SearchID.row("t-garden"))
        try await screen.until("the result opens its thread") {
            screen.label(of: ThreadView.ID.body("m-garden-1"))?.contains("the tulip bulbs arrive next week") == true
        }
        #expect(screen.label(of: ThreadView.ID.subject) == "Garden club minutes")
        try await screen.back()
        try await screen.until("back returns to the results") { screen.shows(SearchID.row("t-garden")) }
        try await screen.until("the search field keeps the text") { screen.searchText == "tulip" }

        try await screen.search("coast")
        try await screen.until("no results") { screen.shows(SearchID.noResults) }
        #expect(!screen.shows(SearchID.row("t-trip")), "The archived thread is in the default search")

        try await screen.turnOnAllMail()
        try await screen.until("All Mail finds the archived thread") { screen.shows(SearchID.row("t-trip")) }
        #expect(screen.label(of: SearchID.row("t-trip"))?.contains("Train tickets for the coast") == true)
        try await screen.open(SearchID.row("t-trip"))
        try await screen.until("the archived thread opens") {
            screen.label(of: ThreadView.ID.body("m-trip-1"))?.contains("we leave at 8:40") == true
        }
        try await screen.back()
        try await screen.until("back returns to the All Mail results") { screen.shows(SearchID.row("t-trip")) }

        try await screen.closeSearch()
        try await screen.until("closing shows the inbox again") { screen.shows(InboxView.ID.row("t-garden")) }
        try await screen.search("coast")
        try await screen.until("the new session's search has no results") { screen.shows(SearchID.noResults) }
        #expect(screen.value(of: SearchID.allMail) == "0", "All Mail was remembered")
        #expect(screen.mail.search.allMail == false)
    }

    /// A row's VoiceOver actions, Archive and Move to Trash, archive and trash its thread: the archived thread is found
    /// only with All Mail on, and the trashed one nowhere, once Gmail has answered too. The swipes that do the same are
    /// a real gesture (decision 0133), so `SearchTests` testRightSwipeArchivesAndLeftSwipeMovesToTrash keeps them.
    @Test func voiceOversArchiveAndTrashActionsArchiveAndTrashTheThread() async throws {
        let screen = try await SearchScreen.open()
        defer { screen.close() }
        try screen.rowAction("Archive", on: InboxView.ID.row("t-lunch"))
        try await screen.until("the archived row leaves the inbox") { !screen.shows(InboxView.ID.row("t-lunch")) }
        #expect(screen.shows(InboxView.ID.row("t-news")))
        try screen.rowAction("Move to Trash", on: InboxView.ID.row("t-news"))
        try await screen.until("the trashed row leaves the inbox") { !screen.shows(InboxView.ID.row("t-news")) }

        try await screen.search("lunch")
        try await screen.until("the inbox search has no results") { screen.shows(SearchID.noResults) }
        try await screen.turnOnAllMail()
        try await screen.until("the archive remains in All Mail") { screen.shows(SearchID.row("t-lunch")) }

        try await screen.search("Hollow Lane Gazette")
        try await screen.until("Gmail has answered and nothing matches") {
            screen.elements(SearchID.noResults).contains { $0.accessibilityLabel == "Nothing in your mail matches." }
        }
        #expect(!screen.shows(SearchID.row("t-news")), "The trashed thread is in All Mail")
    }

    /// FR-29 for mail the phone never held (decision 0070): with All Mail on, Gmail's search finds an archived thread
    /// no sync stored; its row opens the thread, fetched whole, and it never enters the inbox. With All Mail off, it
    /// isn't found.
    @Test(arguments: ThreadActionsSide.allCases)
    func aThreadsArchiveAndTrashSitOnTheChosenSide(side: ThreadActionsSide) async throws {
        let previous = UserDefaults.standard.string(forKey: ThreadActionsSide.key)
        UserDefaults.standard.set(side.rawValue, forKey: ThreadActionsSide.key)
        defer { UserDefaults.standard.set(previous, forKey: ThreadActionsSide.key) }
        let screen = try await SearchScreen.open()
        defer { screen.close() }
        try await screen.open(InboxView.ID.row("t-garden"))
        let buttons = ["thread-archive", "thread-trash", "thread-more-actions"]
        try await screen.until("the thread's bar shows") { buttons.allSatisfy(screen.shows) }
        let centres = try buttons.map {
            let frame = try #require(screen.elements($0).first).accessibilityFrame
            return CGPoint(x: frame.midX, y: frame.midY)
        }
        print("SearchResultsViewTests: the thread's bar with Archive and Trash \(side): \(centres)")
        // CI's iPhone Duo gave all three one x: the order then runs down the bar, not across it.
        let across = Set(centres.map { $0.x.rounded() }).count > 1
        let places = centres.map { across ? $0.x : $0.y }
        let order = zip(buttons, places).sorted { $0.1 < $1.1 }.map(\.0)
        let expected = side == .left ? buttons : [buttons[2], buttons[0], buttons[1]]
        #expect(order == expected, "\(centres)")
    }

    @Test func archiveAndTrashMoveOnToTheThreadBelowAndBackToTheInboxAfterTheLast() async throws {
        let screen = try await SearchScreen.open()
        defer { screen.close() }
        let threads = screen.mail.threads
        try #require(threads.count == 3)
        try await screen.open(InboxView.ID.row(threads[0].id))
        try await screen.until("the first thread shows") { screen.shows("thread-archive") }

        for (action, next) in [("thread-archive", threads[1]), ("thread-trash", threads[2])] {
            try await screen.press(action)
            try await screen.until("\(next.subject) shows") {
                screen.label(of: ThreadView.ID.subject) == next.subject && screen.shows("thread-archive")
                    && screen.mail.threads.first?.id == next.id
            }
        }
        try await screen.press("thread-archive")
        try await screen.until("the inbox is back, empty") {
            screen.mail.threads.isEmpty && !screen.shows(ThreadView.ID.subject)
        }
    }

    @Test func theOpenThreadKeepsItsPlaceWhenItLeavesTheList() {
        #expect(ThreadPagerView.pages(previous: ["a", "b", "c"], live: ["a", "c"], current: "b") == ["a", "b", "c"])
        #expect(ThreadPagerView.pages(previous: ["a", "b"], live: ["new", "a", "b"], current: "b") == ["new", "a", "b"])
        #expect(ThreadPagerView.pages(previous: [], live: [], current: "a") == ["a"])
        // New mail arrives as the open thread leaves: the one that was below it stays next.
        #expect(ThreadPagerView.pages(previous: ["a", "b", "c"], live: ["new", "a", "c"], current: "b")
            == ["new", "a", "b", "c"])
        #expect(ThreadPagerView.pages(previous: ["a", "b"], live: ["new", "a"], current: "b") == ["new", "a", "b"])
    }

    /// Decision 0188: a neighbour draws no mail, so it loads nothing from outside.
    @Test func aNeighbourNotYetOnScreenDrawsNoMail() async throws {
        let screen = try await SearchScreen.open()
        defer { screen.close() }
        try await screen.open(InboxView.ID.row("t-garden"))
        try await screen.until("the thread shows") { screen.shows(ThreadView.ID.body("m-garden-1")) }
        #expect(!screen.shows(ThreadView.ID.body("m-news-1")), "The thread above drew its mail")
        #expect(!screen.shows(ThreadView.ID.body("m-lunch-1")), "The thread below drew its mail")
        // The opened thread is the one on screen, not only in the tree.
        try await screen.until("the opened thread is on screen") {
            let x = screen.elements(ThreadView.ID.body("m-garden-1")).first?.accessibilityFrame.midX ?? -1
            return (0...390).contains(x)
        }
    }

    @Test func archiveMovesOnThroughSearchResults() async throws {
        let screen = try await SearchScreen.open()
        defer { screen.close() }
        try await screen.search("Ada")
        try await screen.until("both of Ada's threads are found") {
            screen.mail.search.results.map(\.id) == ["t-garden", "t-lunch"] && screen.shows(SearchID.row("t-garden"))
        }
        try await screen.open(SearchID.row("t-garden"))
        try await screen.until("the thread offers Archive") { screen.shows("thread-archive") }

        try await screen.press("thread-archive")

        try await screen.until("the next result shows, not the inbox's next thread") {
            screen.label(of: ThreadView.ID.subject) == "Lunch on Friday"
        }
    }

    @Test func allMailFindsAndOpensArchivedMailOnlyGmailHolds() async throws {
        let screen = try await SearchScreen.open()
        defer { screen.close() }
        #expect(!screen.shows(InboxView.ID.row("t-pottery")), "The archived thread is in the inbox")

        try await screen.search("pottery")
        try await screen.until("no results with All Mail off") { screen.shows(SearchID.noResults) }
        #expect(!screen.shows(SearchID.row("t-pottery")), "Found with All Mail off")

        try await screen.turnOnAllMail()
        try await screen.until("All Mail finds the thread only Gmail holds") { screen.shows(SearchID.row("t-pottery")) }
        let label = screen.label(of: SearchID.row("t-pottery")) ?? ""
        #expect(label.contains("Pottery class moves to Thursday"), "Got: \(label)")
        #expect(label.contains("Mara Lind"), "Got: \(label)")

        try await screen.open(SearchID.row("t-pottery"))
        try await screen.until("the thread is fetched and shown") {
            screen.label(of: ThreadView.ID.body("m-pottery-1"))?.contains("Bring an apron") == true
        }
        #expect(screen.fetcher.calls == ["t-pottery"])
        try await screen.back()
        try await screen.until("back returns to the results") { screen.shows(SearchID.row("t-pottery")) }

        try await screen.closeSearch()
        try await screen.until("closing shows the inbox again") { screen.shows(InboxView.ID.row("t-garden")) }
        #expect(!screen.shows(InboxView.ID.row("t-pottery")), "The fetched thread entered the inbox")
        #expect(!screen.mail.threads.contains { $0.id == "t-pottery" })
    }

    /// Archiving a search result's thread from its thread view closes it onto the inbox search, run again: no results,
    /// the text kept and All Mail still off. The search is minimized, so this test opens it with the toolbar's Search
    /// button on every device, where the others use the field wherever the system shows one.
    @Test func archivingFromInboxSearchRefreshesItsResults() async throws {
        let screen = try await SearchScreen.open(minimizedSearch: true)
        defer { screen.close() }
        try await screen.search("tulip")
        #expect(screen.searchOpenings.count == 1 && screen.searchOpenings.allSatisfy(\.isButton),
                "The minimized search opened without its button: \(screen.searchOpenings)")
        try await screen.until("the garden thread is found") { screen.shows(SearchID.row("t-garden")) }
        try await screen.open(SearchID.row("t-garden"))
        try await screen.until("the thread offers Archive") { screen.shows("thread-archive") }

        try await screen.press("thread-archive")

        try await screen.until("the thread closes") { !screen.shows(ThreadView.ID.subject) }
        try await screen.until("the results are run again") { screen.shows(SearchID.noResults) }
        #expect(!screen.shows(SearchID.row("t-garden")))
        #expect(screen.value(of: SearchID.allMail) == "0")
        try await screen.until("the search field keeps the text") { screen.searchText == "tulip" }
    }

    /// FR-30: with Gmail unreachable, on the store an earlier sync left, a search finds a cached thread, and its row
    /// opens the thread from the store.
    @Test func searchFindsCachedMailOffline() async throws {
        let screen = try await SearchScreen.open(offline: true)
        defer { screen.close() }
        try await screen.search("tulip")
        try await screen.until("offline search finds the cached thread") { screen.shows(SearchID.row("t-garden")) }
        try await screen.open(SearchID.row("t-garden"))
        try await screen.until("the cached thread opens") {
            screen.label(of: ThreadView.ID.body("m-garden-1"))?.contains("the tulip bulbs arrive next week") == true
        }
        #expect(screen.fetcher.calls.isEmpty, "An inbox thread was fetched")
    }

    /// FR-29 and FR-30 with Gmail unreachable: All Mail keeps the stored results, says they are from this iPhone
    /// only, and shows no error.
    @Test func allMailOfflineKeepsStoredResults() async throws {
        let screen = try await SearchScreen.open(offline: true)
        defer { screen.close() }
        try await screen.search("tulip")
        try await screen.until("offline search finds the cached thread") { screen.shows(SearchID.row("t-garden")) }

        try await screen.turnOnAllMail()

        try await screen.until("a line says the results are local") { screen.shows(SearchID.phoneOnly) }
        #expect(screen.shows(SearchID.row("t-garden")), "The stored result went")
        #expect(!screen.shows(SearchID.failed), "The search showed as failed")
        #expect(screen.presented == nil, "An error was shown as an alert")
    }
}

/// `MainView`'s inbox on fixture mail, signed in, on screen in a key window of the test host's scene until `close()`,
/// with its accessibility elements made as UI tests and VoiceOver have them made. Elements are found by their
/// identifiers, in the whole window: the navigation bar's and the search field's too.
@MainActor
private final class SearchScreen {
    let mail: MailModel
    let fetcher: FakeThreadFetch
    private let auth: AuthModel
    private let window: UIWindow
    private let previousKey: UIWindow?
    private let setAutomation: @convention(c) (Int32) -> Void
    private let automationWasOn: Int32

    /// How a `search(_:)` reached the field: the field itself, where the system shows it, or the toolbar's Search button
    /// that stands in for it until it is tapped, pressed by either of the two ways `search(_:)` has.
    enum SearchOpening: String, CustomStringConvertible {
        case field
        case buttonPrimaryAction = "the Search button, by performPrimaryAction()"
        case buttonActivate = "the Search button, by accessibilityActivate()"

        var isButton: Bool { self != .field }
        var description: String { rawValue }
    }

    /// How each `search(_:)` so far reached the field, in order. Each is also printed to the test's output.
    private(set) var searchOpenings: [SearchOpening] = []

    /// The inbox, with the search field ready to type in. `offline`: Gmail's search and fetch fail as with no network.
    /// `minimizedSearch`: the search shows as a toolbar button until it is pressed, as the system shows it where there
    /// is no room for the field (CI's iPhone Duo on iOS 27.1), through SwiftUI's `searchToolbarBehavior(.minimize)` on
    /// the navigation stack, outside `InboxView`. It takes the key window's turn (`KeyWindowTurn`), which `close()`
    /// gives back.
    static func open(offline: Bool = false, minimizedSearch: Bool = false) async throws -> SearchScreen {
        let store = try SearchFixture.store()
        let fetcher = FakeThreadFetch(store: store, offline: offline)
        let mail = MailModel(
            store: store, syncer: StoreSyncer(store: store), attachments: FakeAttachmentCache(), sender: FakeMailSender(),
            drafts: .temporary(), gmailSearch: FakeGmailSearch(store: store, offline: offline), threadFetcher: fetcher)
        let auth = AuthModel(
            setup: .configured(google: FakeGoogleSignInClient(), service: TestMailService()),
            secrets: InMemorySecretStore(), onSignOut: {})
        await auth.start()
        await auth.signIn()
        await KeyWindowTurn.take()
        let screen: SearchScreen
        do {
            screen = try SearchScreen(mail: mail, auth: auth, fetcher: fetcher, minimizedSearch: minimizedSearch)
        } catch {
            KeyWindowTurn.give()
            throw error
        }
        var ready = false
        defer { if !ready { screen.close() } }
        try await screen.until("the inbox shows") { screen.shows(InboxView.ID.row("t-garden")) }
        ready = true
        return screen
    }

    private init(mail: MailModel, auth: AuthModel, fetcher: FakeThreadFetch, minimizedSearch: Bool) throws {
        self.mail = mail
        self.auth = auth
        self.fetcher = fetcher
        let accountID = try #require(auth.mailAccountID)
        let triage = ThreadTriageActions(auth: auth, mail: mail, accountID: accountID)
        // SwiftUI makes accessibility elements only while something asks for them: turn on what UI tests turn on.
        let library = try #require(dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW))
        let get = unsafeBitCast(
            try #require(dlsym(library, "_AXSAutomationEnabled")), to: (@convention(c) () -> Int32).self)
        setAutomation = unsafeBitCast(
            try #require(dlsym(library, "_AXSSetAutomationEnabled")), to: (@convention(c) (Int32) -> Void).self)
        automationWasOn = get()
        setAutomation(1)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        previousKey = scene.keyWindow
        window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = UIHostingController(rootView: NavigationStack {
            InboxView(mail: mail, accountID: accountID)
        }
        .searchToolbarBehavior(minimizedSearch ? .minimize : .automatic)
        .environment(\.threadTriage, triage)
        .installsMailRedaction())
        // Key, so the search field can take the cursor.
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
    }

    func close() {
        window.endEditing(true)
        window.isHidden = true
        window.rootViewController = nil
        previousKey?.makeKey()
        mail.search.end()
        setAutomation(automationWasOn)
        KeyWindowTurn.give()
    }

    /// Waits a turn at a time, for up to 30 seconds, for `condition`, and fails with `what` if it never holds. The
    /// limit is for a loaded CI host (load 365 on GitHub's runner): each wait ends as soon as its condition holds.
    func until(_ what: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(condition(), "Never: \(what)")
    }

    /// The accessibility elements with identifier `id`, in the window as it is now.
    func elements(_ id: String) -> [NSObject] {
        Self.tree(window).filter { $0.isAccessibilityElement && Self.identifier(of: $0) == id }
    }

    func shows(_ id: String) -> Bool { !elements(id).isEmpty }

    func label(of id: String) -> String? { elements(id).first?.accessibilityLabel }

    func value(of id: String) -> String? { elements(id).first?.accessibilityValue }

    /// What the system search field holds.
    var searchText: String? { searchField?.text }

    /// What the window's root presents, such as an alert.
    var presented: UIViewController? { window.rootViewController?.presentedViewController }

    /// Puts the cursor in the search field, as a tap on it does, and types `text` in place of what it held, as the
    /// keyboard does: the field's binding gives it to the search. Where the system shows the search minimized, as a
    /// toolbar button with no field until it is tapped (the deleted UI tests' `openSearch` tapped it the same way; CI's
    /// iPhone Duo on iOS 27.1 showed no field), the button is pressed first, as a tap does. The way it took is added to
    /// `searchOpenings` and printed, which xcodebuild's own log keeps (`ios/build/xcodebuild.log`) and `test-ios`'s
    /// printed log, xcbeautify's, drops. Which device takes which: an iPhone 18 Pro on iOS 27.0 shows the field, but
    /// with `open(minimizedSearch: true)`, where its button is a `UIControl`, pressed by `performPrimaryAction()`;
    /// CI's iPhone Duo on iOS 27.1 shows the button in every test. `archivingFromInboxSearchRefreshesItsResults` takes
    /// the button on every device. No run seen takes the `accessibilityActivate()` fallback, for a button that isn't a
    /// `UIControl`: whether the Duo does shows only in its xcodebuild log, which CI doesn't keep.
    func search(_ text: String) async throws {
        try await settle()
        try await until("the search field or its button shows") { searchField != nil || searchButton != nil }
        let opening: SearchOpening
        if searchField == nil, let button = searchButton {
            if let control = button as? UIControl {
                opening = .buttonPrimaryAction
                control.performPrimaryAction()
            } else {
                opening = .buttonActivate
                try #require(button.accessibilityActivate(), "The search button didn't activate")
            }
            try await until("the search button opens the field") { searchField != nil }
            try await settle()
        } else {
            opening = .field
        }
        searchOpenings.append(opening)
        print("SearchResultsViewTests: the search for \"\(text)\" reached the field through \(opening)")
        let field = try #require(searchField, "No search field")
        if !field.isFirstResponder {
            try #require(field.becomeFirstResponder(), "The search field didn't take the cursor")
        }
        try await until("the search session starts") { mail.search.isActive }
        field.selectAll(nil)
        field.insertText(text)
        try await until("the search has the text") { mail.search.text == text }
    }

    /// Turns the All Mail switch on, as a tap or VoiceOver's double-tap does.
    func turnOnAllMail() async throws {
        try await until("the All Mail switch shows, off") { value(of: SearchID.allMail) == "0" }
        try activate(SearchID.allMail)
        try await until("All Mail is on") { value(of: SearchID.allMail) == "1" }
    }

    /// Opens row `id`, as a tap or VoiceOver's double-tap does: its navigation link pushes the thread.
    func open(_ id: String) async throws {
        try await settle()
        try activate(id)
        try await until("\(id) opens") { !shows(id) }
    }

    /// The navigation bar's back button, as a tap presses it.
    func back() async throws {
        try await press("BackButton")
        try await until("the thread closes") { !elements("BackButton").contains { $0.accessibilityLabel == "Inbox" } }
        // The pop takes the search field out of the window and puts it back as it ends.
        try await settle()
    }

    /// The search field's close button, as a tap presses it, which ends the search session.
    func closeSearch() async throws {
        try await settle()
        try await until("the close button shows") { closeButton != nil }
        let close = try #require(closeButton, "No close button")
        close.performPrimaryAction()
        try await until("the search session ends") { !mail.search.isActive }
    }

    /// Presses the navigation bar button `id`, as a tap does: its primary action runs.
    func press(_ id: String) async throws {
        try await settle()
        try await until("the button \(id) shows") { control(id) != nil }
        let button = try #require(control(id), "No button \(id)")
        button.performPrimaryAction()
    }

    private func control(_ id: String) -> UIControl? { elements(id).first { $0 is UIControl } as? UIControl }

    private var closeButton: UIControl? {
        Self.tree(window).first { $0 is UIControl && $0.accessibilityLabel == "close" } as? UIControl
    }

    /// Waits for the window's transitions to end, such as the search field's presentation as it takes the cursor
    /// or a push: UIKit drops a push or pop asked for during one, where a person's tap would wait for it.
    private func settle() async throws {
        try await until("the transitions end") { isSettled }
    }

    /// Runs the custom action `name` of row `id`, as VoiceOver's actions rotor does.
    func rowAction(_ name: String, on id: String) throws {
        let row = try #require(elements(id).first, "No \(id)")
        let action = try #require(row.accessibilityCustomActions?.first { $0.name == name }, "\(id) has no \(name)")
        try #require(action.actionHandler?(action) == true, "\(name) didn't run")
    }

    private func activate(_ id: String) throws {
        let element = try #require(elements(id).first, "No \(id)")
        try #require(element.accessibilityActivate(), "\(id) didn't activate")
    }

    /// Whether no view controller in the window is in a transition.
    private var isSettled: Bool {
        func settled(_ controller: UIViewController) -> Bool {
            controller.transitionCoordinator == nil && controller.children.allSatisfy(settled)
                && (controller.presentedViewController.map(settled) ?? true)
        }
        return window.rootViewController.map(settled) ?? true
    }

    private var searchField: UISearchTextField? {
        Self.tree(window).lazy.compactMap { $0 as? UISearchTextField }.first
    }

    /// The toolbar's Search button, where the system shows one in place of the field until it is tapped.
    private var searchButton: NSObject? {
        Self.tree(window).first {
            !($0 is UITextField) && $0.accessibilityLabel == "Search" && $0.accessibilityTraits.contains(.button)
        }
    }

    /// Every accessibility element and view under `object` that is on screen: SwiftUI's elements and UIKit's views
    /// both, but none in a hidden view, such as a list's cell kept for reuse.
    private static func tree(_ object: NSObject) -> [NSObject] {
        if let view = object as? UIView, view.isHidden || view.alpha == 0 { return [] }
        var children = object.accessibilityElements?.compactMap { $0 as? NSObject } ?? []
        if let view = object as? UIView {
            children += view.subviews.filter { subview in !children.contains { $0 === subview } }
        }
        return [object] + children.flatMap(tree)
    }

    /// SwiftUI's accessibility elements answer `accessibilityIdentifier` without declaring the protocol for it.
    private static func identifier(of object: NSObject) -> String {
        guard object.responds(to: NSSelectorFromString("accessibilityIdentifier")) else { return "" }
        return object.value(forKey: "accessibilityIdentifier") as? String ?? ""
    }
}

/// Made-up people on example.com, as the fake Gmail's fixture mailbox has them: four inbox threads, an archived
/// thread the store holds, and an archived thread only Gmail holds.
private enum SearchFixture {
    static let ada = EmailAddress(name: "Ada Fernsby", address: "ada@example.com")
    static let bruno = EmailAddress(name: "Bruno Quill", address: "bruno@example.com")
    static let gazette = EmailAddress(name: "Hollow Lane Gazette", address: "news@example.com")
    static let mara = EmailAddress(name: "Mara Lind", address: "mara@example.com")
    static let me = EmailAddress(name: "Sam Tester", address: "sam@example.com")

    static func message(
        _ id: String, thread: String, minutes: Double, from: EmailAddress, subject: String, inbox: Bool = true
    ) -> Message {
        Message(id: id, threadID: thread, internalDate: Date(timeIntervalSince1970: 1_797_000_000 + minutes * 60),
                labelIDs: inbox ? [PillarStore.Label.inboxID] : [], snippet: "Snippet of \(id)",
                headers: MessageHeaders(subject: subject, from: from, to: [me]))
    }

    static func body(_ text: String) -> [MessagePart] {
        [MessagePart(partID: "0", mimeType: "text/plain", text: text, size: text.utf8.count)]
    }

    /// What a sync stored: the inbox, and an archived thread.
    static func store() throws -> MailStore {
        let store = try MailStore.inMemory()
        try store.apply(SyncBatch(
            messages: [
                message("m-lunch-1", thread: "t-lunch", minutes: 0, from: ada, subject: "Lunch on Friday"),
                message("m-garden-1", thread: "t-garden", minutes: 10, from: ada, subject: "Garden club minutes"),
                message("m-news-1", thread: "t-news", minutes: 20, from: gazette, subject: "This week on Hollow Lane"),
                message("m-trip-1", thread: "t-trip", minutes: 30, from: bruno, subject: "Train tickets for the coast",
                        inbox: false),
            ],
            bodyParts: [
                "m-lunch-1": body("Are we still on for Friday?"),
                "m-garden-1": body("Good news: the tulip bulbs arrive next week."),
                "m-news-1": body("The street fair is on Saturday."),
                "m-trip-1": body("Tickets are booked: we leave at 8:40."),
            ],
            historyID: "100"))
        return store
    }

    /// The thread only Gmail holds, out of the inbox.
    static let pottery = message("m-pottery-1", thread: "t-pottery", minutes: 5, from: mara,
                                 subject: "Pottery class moves to Thursday", inbox: false)
    static let potteryBody = body("Same time, new day. Bring an apron.")
}

/// Gmail's search as the fake Gmail answers it: each stored thread that matches, but those in Trash, and the thread
/// only Gmail holds for "pottery". Offline, it fails as with no network.
private struct FakeGmailSearch: GmailSearching {
    let store: MailStore
    let offline: Bool

    func search(_ text: String, pageToken: String?) async throws -> GmailSearchPage {
        if offline { throw URLError(.notConnectedToInternet) }
        var threads = try store.search(text, scope: .everythingStored)
        if text.localizedCaseInsensitiveContains("pottery"),
           let row = InboxThread(id: SearchFixture.pottery.threadID, messages: [SearchFixture.pottery], ownAddresses: []) {
            threads.append(row)
        }
        return GmailSearchPage(threads: threads)
    }
}

/// The thread fetch a search result opens with, as `ThreadFetcher` does it: Gmail's copy stored whole, out of the
/// inbox. Offline, it fails as with no network. It records the threads it was asked for.
private final class FakeThreadFetch: ThreadFetching, @unchecked Sendable {
    private let store: MailStore
    private let offline: Bool
    private let lock = NSLock()
    private var fetched: [String] = []

    init(store: MailStore, offline: Bool) {
        self.store = store
        self.offline = offline
    }

    var calls: [String] { lock.withLock { fetched } }

    func fetchMissingVerdicts(threadID: String) async throws {}

    func fetch(threadID: String) async throws {
        lock.withLock { fetched.append(threadID) }
        if offline { throw URLError(.notConnectedToInternet) }
        if threadID == SearchFixture.pottery.threadID {
            try store.apply(SyncBatch(
                messages: [SearchFixture.pottery], bodyParts: [SearchFixture.pottery.id: SearchFixture.potteryBody]))
        }
    }
}

/// Writes each thread action to the store as `SyncEngine` does before it delivers the change to Gmail.
private final class StoreSyncer: MailSyncing {
    private let store: MailStore

    init(store: MailStore) { self.store = store }

    func sync() async throws -> SyncEngine.Outcome { .incremental }
    func cancelSync() async {}
    func cancel() async {}

    func archive(threadID: String, accountID: String) async throws {
        _ = try store.archive(threadID: threadID, accountID: accountID)
    }

    func trash(threadID: String, accountID: String, visibleMessageIDs: Set<String>?) async throws {
        _ = try store.trash(threadID: threadID, accountID: accountID, visibleMessageIDs: visibleMessageIDs)
    }

    func markRead(threadID: String, accountID: String, messageIDs: Set<String>) async throws {
        _ = try store.markRead(threadID: threadID, accountID: accountID, messageIDs: messageIDs)
    }
}
