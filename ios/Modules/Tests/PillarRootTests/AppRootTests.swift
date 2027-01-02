import Foundation
import MailFeature
import PillarAuth
import PillarStore
import PillarSync
import Testing
@testable import PillarRoot

/// The session, the mail and the sign-out as an app target gets them.
///
/// The fake Gmail is one for the process, and `.serialized` orders only a suite's own tests. So every test of this bundle
/// that builds a root on the fakes, which starts it, or serves a mode belongs in this suite: from another, it could
/// switch the mode under a sync here.
@MainActor @Suite(.serialized)
struct AppRootTests {
    /// What sign-out ended, in order, each with whether the mail and the draft were still there.
    @MainActor private final class Ends {
        var order: [String] = []
        func add(_ name: String, _ mail: MailModel?) {
            let isWhole = (try? mail?.store.historyID()) != nil && mail.flatMap { $0.drafts.load(in: $0.store) } != nil
            order.append(isWhole ? name : "\(name), after the mail")
        }
    }

    /// A launch on `arguments` with one mail and a draft, and the hooks an app target sets on the mail.
    private func launch(_ arguments: [String], _ ends: Ends) throws -> AppRoot {
        let root = AppRoot(arguments: arguments, info: [:], environment: testHost, platform: .test()) { _, mail in
            { ends.add("platform", mail) }
        }
        root.mail.setComposeHooks(
            close: { [mail = root.mail] in ends.add("compose", mail) },
            forgetLink: { [mail = root.mail] in ends.add("link", mail) })
        root.mail.setKeptPagesHook { [mail = root.mail] in ends.add("pages", mail) }
        try root.mail.store.apply(.oneMail)
        root.mail.drafts.save(Draft(id: UUID(), to: "ada@example.com"))
        return root
    }

    @Test(arguments: [[], ["--pillar-fake-auth=signed-in"]])
    func testHostRunsOnTheFakesEvenWhenConfigured(arguments: [String]) {
        // A local config with real client IDs must not make tests reach Google, the service, the Keychain or the files of
        // an installed app.
        var asked: [String] = []
        let platform = AppPlatform.test(
            makeGoogle: { _ in asked.append("Google"); return FakeGoogleSignInClient() },
            makeSecrets: { _, _ in asked.append("Keychain"); return InMemorySecretStore() },
            folders: { asked.append("folders"); return AppFolders(in: nil) },
            fakeFolderParent: { asked.append("fake folder"); return nil })
        let root = AppRoot(arguments: arguments, info: configuredInfo, environment: testHost, platform: platform,
                           endsAtSignOut: { _, _ in {} })
        #expect(asked == [])
        #expect(!root.mail.store.isUnavailableFallback)
    }

    /// `scripts/test-mac` launches the Mac app with its tests in it and sets only the second.
    @Test(arguments: ["XCTestConfigurationFilePath", "XCTestBundlePath"])
    func eitherOfXCTestsVariablesMakesATestHost(variable: String) {
        #expect(AppEnvironment.isTestHost([variable: "set"]))
        #expect(!AppEnvironment.isTestHost(["PATH": "/usr/bin"]))
    }

    @Test func signOutEndsThePlatformThenComposeThenErasesTheMail() async throws {
        let ends = Ends()
        let root = try launch(["--pillar-fake-auth=signed-in"], ends)
        await root.session.auth.start()
        try #require(root.session.auth.isSignedIn)
        #expect(ends.order == [])

        await root.session.auth.signOut()

        #expect(root.session.auth.state == .signedOut(nil))
        #expect(ends.order == ["platform", "compose", "link", "pages, after the mail"])
        #expect(try root.mail.store.historyID() == nil)
        #expect(root.mail.drafts.load(in: root.mail.store) == nil)
    }

    @Test func theMailTakesItsTokensFromTheSessionThatIsInPlace() async throws {
        let root = try launch(["--pillar-ui-tests", "--pillar-fake-auth=offline"], Ends())
        await root.session.auth.start()
        let first = root.session.auth
        await #expect(throws: (any Error).self) { try await root.session.accessToken() }
        let scenarios = try #require(root.uiTestScenarios(commands: [:]))
        defer { FakeGmailServer.serve(.offline) }

        await scenarios.receive(UITestScenarios.scenarioPrefix + "signed-in.ok.fixture")
        #expect(root.session.auth !== first && root.session.generation == 1)
        await root.session.auth.start()
        await root.mail.refresh()

        // The fake Gmail's own mail, in place of what the launch had.
        #expect(root.mail.lastFailureDiagnostic == nil)
        #expect(!root.mail.threads.isEmpty && !root.mail.threads.contains { $0.id == "t1" })
        #expect(root.mail.drafts.load(in: root.mail.store) == nil)
    }

    /// A switch signs the old sign-in out, which ends the push registration, but leaves the mail to the scenario.
    @Test func aSwitchThatKeepsTheStoreEndsThePlatformAndErasesNothing() async throws {
        let ends = Ends()
        let root = try launch(["--pillar-ui-tests", "--pillar-fake-auth=signed-in"], ends)
        await root.session.auth.start()
        let scenarios = try #require(root.uiTestScenarios(commands: [:]))
        defer { FakeGmailServer.serve(.offline) }

        await scenarios.receive(UITestScenarios.scenarioPrefix + "signed-in.ok.offline.keep-store")
        #expect(ends.order == ["platform", "link"])
        #expect(root.mail.threads.map(\.id) == ["t1"])
        #expect(root.mail.drafts.load(in: root.mail.store) != nil)

        // The next sign-out is the user's, and erases the mail.
        await root.session.auth.start()
        await root.session.auth.signOut()
        #expect(ends.order == ["platform", "link", "platform", "compose", "link", "pages, after the mail"])
        #expect(try root.mail.store.historyID() == nil)
    }

    @Test func aLaunchWithoutTheArgumentListensForNoScenario() throws {
        #expect(try launch(["--pillar-fake-auth=signed-in"], Ends()).uiTestScenarios(commands: [:]) == nil)
    }
}
