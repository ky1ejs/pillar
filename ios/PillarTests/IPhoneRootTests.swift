import Foundation
import MailFeature
import MailWeb
import PillarAuth
import PillarRoot
import PillarStore
import PillarSync
import SwiftUI
import Testing
import WebKit
@testable import Pillar

/// The root as the iPhone app builds it. `PillarRootTests`, in the modules' tests, has the root alone.
@MainActor
struct IPhoneRootTests {
    @Test func thisProcessIsATestHost() {
        #expect(AppEnvironment.isTestHost(ProcessInfo.processInfo.environment))
    }

    @Test func theAppsOwnCommandsKeepTheNamesTheUITestsPost() {
        #expect(UITestScenarios.iPhoneCommands.keys.sorted() == [
            "dev.kylejs.pillar.ui-tests.paste", "dev.kylejs.pillar.ui-tests.report",
        ])
    }

    @Test func theAppsSecretsAreInTheKeychain() {
        // What the app passes by default. Building the store touches no Keychain.
        #expect("\(type(of: AppPlatform.keychainSecrets("dev.kylejs.pillar.test", nil)))" == "KeychainSecretStore")
    }

    /// What an installed build left, written here by the names and places as they are on a phone, is what this build's
    /// launch finds: the session, the inbox, the draft and the pictures. A sign-out then erases all of it.
    @Test func aLaunchFindsWhatAnInstalledBuildKept() async throws {
        let files = FileManager.default
        let folder = URL.applicationSupportDirectory.appending(path: "Pillar", directoryHint: .isDirectory)
        // What the simulator's own app keeps there, put back at the end.
        let aside = URL.applicationSupportDirectory.appending(path: "Pillar-\(UUID().uuidString)")
        let hadFiles = files.fileExists(atPath: folder.path)
        if hadFiles { try files.moveItem(at: folder, to: aside) }
        defer {
            try? files.removeItem(at: folder)
            if hadFiles { try? files.moveItem(at: aside, to: folder) }
        }
        let caches = ["Attachments/m1/2", "RemoteImages/kept.image", "DomainIcons/kept.image"].map { folder.appending(path: $0) }
        for file in caches {
            try files.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("kept".utf8).write(to: file)
        }
        try MailStore(url: folder.appending(path: "Mail.sqlite")).apply(.oneMail)
        let draftID = "6F1C2B1E-0C9B-4B57-9B0E-3C6E3B7C9A11"
        try Data("""
            {"id":"\(draftID)","to":"ada@example.com","cc":"","bcc":"","subject":"Friday","body":"","unconfirmed":false}
            """.utf8).write(to: folder.appending(path: "Draft.json"))
        // The Keychain, by service and access group.
        let session = InMemorySecretStore()
        try session.write(
            Data(#"{"account":{"userID":"fake-user-pat","email":"pat@example.com"},"handOff":{"linked":{}}}"#.utf8),
            for: "session-record")
        let keychain: [[String?]: InMemorySecretStore] = [["dev.kylejs.pillar.auth", nil]: session]
        let google = FakeGoogleSignInClient()
        google.restoreResult = .success(true)

        let root = AppRoot(
            arguments: [], info: configuredInfo, environment: [:],
            platform: .iPhone(makeGoogle: { _ in google }, makeSecrets: { keychain[[$0, $1]] ?? InMemorySecretStore() }),
            endsAtSignOut: { _, _ in {} })
        await root.session.auth.start()

        #expect(root.session.auth.state == .signedIn)
        // A record that isn't found, or names another account than Google's, leaves the service unlinked.
        #expect(root.session.auth.handOff == .delivered)
        #expect(!root.mail.store.isUnavailableFallback)
        #expect(root.mail.threads.map(\.id) == ["t1"])
        #expect(root.mail.drafts.load(in: root.mail.store)?.id.uuidString == draftID)

        await root.session.auth.signOut()

        #expect(root.session.auth.state == .signedOut(nil))
        #expect(try session.read("session-record") == nil)
        #expect(root.mail.threads.isEmpty)
        #expect(root.mail.drafts.load(in: root.mail.store) == nil)
        for file in caches { #expect(!files.fileExists(atPath: file.path), "\(file.lastPathComponent)") }
    }

    /// The fake-data mode's folder is `PillarFake` in Caches, where UI tests keep a store from one launch to the next.
    @Test func aLaunchOnTheFakesKeepsItsFilesInCachesAndEmptiesThemUnlessToldNot() throws {
        let files = FileManager.default
        let folder = URL.cachesDirectory.appending(path: "PillarFake", directoryHint: .isDirectory)
        // What the simulator's own app keeps there, put back at the end.
        let aside = URL.cachesDirectory.appending(path: "PillarFake-\(UUID().uuidString)")
        let hadFiles = files.fileExists(atPath: folder.path)
        if hadFiles { try files.moveItem(at: folder, to: aside) }
        defer {
            FakeGmailServer.serve(.offline)
            try? files.removeItem(at: folder)
            if hadFiles { try? files.moveItem(at: aside, to: folder) }
        }
        let old = folder.appending(path: "Attachments/m1/2")
        try files.createDirectory(at: old.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("kept".utf8).write(to: old)
        func launch(_ arguments: [String]) -> MailModel {
            AppRoot(arguments: ["--pillar-fake-auth=signed-in"] + arguments, info: [:], environment: [:],
                    platform: .iPhone(), endsAtSignOut: { _, _ in {} }).mail
        }

        let first = launch([])
        #expect(!files.fileExists(atPath: old.path), "The last launch's files outlived a launch that keeps nothing")
        #expect(files.fileExists(atPath: folder.appending(path: "Mail.sqlite").path))
        try first.store.apply(.oneMail)

        let second = launch(["--pillar-keep-store"])
        #expect(!second.store.isUnavailableFallback)
        #expect(second.threads.map(\.id) == ["t1"])
    }

    /// Sign-out on the iPhone: the push registration ends, then compose closes, then the mail is erased, and with it the
    /// pages kept of the mails read last.
    @Test func signOutEndsPushThenComposeThenErasesTheMailAndItsPages() async throws {
        let coordinator = PushCoordinator.current
        defer { PushCoordinator.current = coordinator }
        let (root, push, keptPages) = PillarApp.makeRoot(
            arguments: ["--pillar-fake-auth=signed-in"], info: [:],
            environment: ProcessInfo.processInfo.environment, platform: .iPhone())
        let mail = root.mail
        // At once: another test may change the push coordinator while this one waits.
        #expect(push != nil && PushCoordinator.current?.registration === push)
        try mail.store.apply(.oneMail)
        // A mail opened and closed leaves its page.
        let host = try ImageHost()
        host.window.rootViewController = UIHostingController(
            rootView: MailWebView(html: "<p style='height:200px'>Hello</p>", accessibilityID: "m1", open: { _ in }) { EmptyView() }
                .environment(\.keptMailPages, keptPages))
        func webView(in view: UIView?) -> WKWebView? {
            (view as? WKWebView) ?? view?.subviews.lazy.compactMap(webView).first
        }
        #expect(await waitUntil {
            webView(in: host.window.rootViewController?.view).map { $0.bounds.height > 200 && !$0.isLoading } == true
        })
        host.close()
        #expect(await waitUntil { keptPages.messageIDs == ["m1"] })
        let owed = "PillarPushRemovalOwed"
        UserDefaults.standard.set(false, forKey: owed)
        var closed = 0
        mail.setComposeHooks(close: {
            closed += 1
            #expect(UserDefaults.standard.bool(forKey: owed), "The push registration was still up as compose closed")
            #expect((try? mail.store.historyID()) != nil, "The mail was erased before compose closed")
        }, forgetLink: {})
        await root.session.auth.start()
        try #require(root.session.auth.isSignedIn)

        await root.session.auth.signOut()

        #expect(closed == 1)
        #expect(root.session.auth.state == .signedOut(nil))
        #expect(try mail.store.historyID() == nil)
        #expect(keptPages.messageIDs.isEmpty, "A page of the mail outlived the sign-out")
    }
}
