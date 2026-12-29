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
@Suite(.serialized, .timeLimit(.minutes(1)))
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

    @Test func theSearchResultsHaveTheirSwitchAndList() async throws {
        let mail = MailModel(store: try Cached.store(), syncer: ScriptedSyncer())
        mail.search.text = "fernsby"
        while mail.search.phase != .results { try await Task.sleep(for: .milliseconds(10)) }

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
        while mail.search.phase != .results { try await Task.sleep(for: .milliseconds(10)) }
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

    /// The accessibility elements under `view` that have an identifier, a label or a value, once `ready` takes them or 10
    /// seconds pass.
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
        let deadline = ContinuousClock.now + .seconds(10)
        while !ready(under(host)), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        return under(host)
    }
}
