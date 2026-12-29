import MailFeature
import PillarAuth
import PillarStore
import PillarSync
import SwiftUI
import Testing
import UIKit
@testable import Pillar

/// What VoiceOver and the UI tests have of a conversation's row, in the inbox and in a search's results: one element
/// with its combined label, whether it is unread, its identifier and its actions. The identifiers are written out,
/// since the UI tests look for these strings.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct InboxRowAccessibilityTests {
    private struct Row: Equatable {
        var id: String
        var label: String
        var value: String
        var actions: [String]
        var isButton: Bool
    }

    private static func date(minutes: Double) -> String {
        MessageText.listDate(Date(timeIntervalSince1970: 1_797_000_000 + minutes * 60))
    }

    private static let lunch = "Ada Fernsby, Bruno Quill, 2, \(date(minutes: 30)), Lunch on Friday, Snippet of m2"
    private static let garden = "Ada Fernsby, \(date(minutes: 10)), Garden club minutes, Snippet of m3"

    @Test(arguments: [true, false])
    func anInboxRowIsOneButtonWithItsActions(accountIsReady: Bool) async throws {
        let mail = MailModel(store: try Cached.store(), syncer: ScriptedSyncer())
        let auth = AuthModel(
            setup: .configured(google: FakeGoogleSignInClient(), service: TestMailService()),
            secrets: InMemorySecretStore(), onSignOut: {})
        await auth.start()
        await auth.signIn()
        let accountID = try #require(auth.mailAccountID)
        let triage = accountIsReady ? ThreadTriageActions(auth: auth, mail: mail, accountID: accountID) : nil

        let rows = try rows(
            in: NavigationStack { InboxView(mail: mail, accountID: accountID) }.environment(\.threadTriage, triage),
            named: "inbox-row-")

        let actions = accountIsReady ? ["Move to Trash", "Archive"] : []
        #expect(rows == [
            Row(id: "inbox-row-t-lunch", label: Self.lunch, value: "Unread", actions: actions, isButton: true),
            Row(id: "inbox-row-t-garden", label: Self.garden, value: "", actions: actions, isButton: true),
        ])
    }

    @Test func aSearchResultIsOneButtonWithNoActions() async throws {
        let mail = MailModel(store: try Cached.store(), syncer: ScriptedSyncer())
        mail.search.text = "fernsby"
        for _ in 0..<500 where mail.search.phase != .results { try await Task.sleep(for: .milliseconds(10)) }

        let rows = try rows(in: NavigationStack { SearchResultsView(search: mail.search) }, named: SearchID.row(""))

        #expect(rows == [
            Row(id: SearchID.row("t-lunch"), label: Self.lunch, value: "Unread", actions: [], isButton: true),
            Row(id: SearchID.row("t-garden"), label: Self.garden, value: "", actions: [], isButton: true),
        ])
    }

    private func rows(in view: some View, named prefix: String) throws -> [Row] {
        try accessibilityElements(of: view) { element in
            Row(id: element.responds(to: NSSelectorFromString("accessibilityIdentifier"))
                    ? element.value(forKey: "accessibilityIdentifier") as? String ?? "" : "",
                label: element.accessibilityLabel ?? "", value: element.accessibilityValue ?? "",
                actions: element.accessibilityCustomActions?.map(\.name) ?? [],
                isButton: element.accessibilityTraits.contains(.button))
        }
        .filter { $0.id.hasPrefix(prefix) }
    }
}
