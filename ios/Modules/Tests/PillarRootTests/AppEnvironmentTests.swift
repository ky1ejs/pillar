import Foundation
import PillarAuth
import PillarStore
import PillarSync
import Synchronization
import Testing
@testable import PillarRoot

/// What a configured build's root runs on is what its app target passed, and nothing on the fakes is.
@MainActor
struct AppEnvironmentTests {
    /// The root of a configured build outside tests.
    private func configuredRoot(_ platform: AppPlatform) -> AppRoot {
        AppRoot(arguments: [], info: configuredInfo, environment: [:], platform: platform, endsAtSignOut: { _, _ in {} })
    }

    @Test(arguments: [[], ["--pillar-fake-auth=signed-in"]])
    func testHostRunsOnTheFakesEvenWhenConfigured(arguments: [String]) {
        // A local config with real client IDs must not make tests reach Google, the service, the Keychain or the files of
        // an installed app.
        var asked: [String] = []
        let platform = AppPlatform.test(
            makeGoogle: { _ in asked.append("Google"); return FakeGoogleSignInClient() },
            makeSecrets: { _, _ in asked.append("Keychain"); return InMemorySecretStore() },
            folders: { asked.append("folders"); return AppFolders(in: nil) })
        let root = AppRoot(arguments: arguments, info: configuredInfo, environment: testHost, platform: platform,
                           endsAtSignOut: { _, _ in {} })
        #expect(asked == [])
        #expect(!root.mail.store.isUnavailableFallback)
    }

    @Test func aConfiguredBuildUsesItsPlatformsGoogleAndKeychain() throws {
        var googles: [GoogleConfig] = []
        var stores: [[String?]] = []
        let platform = AppPlatform.test(
            makeGoogle: { googles.append($0); return FakeGoogleSignInClient() },
            makeSecrets: { stores.append([$0, $1]); return InMemorySecretStore() })
        _ = configuredRoot(platform)
        #expect(googles == [try AppConfig.load(from: configuredInfo).get().google])
        #expect(stores == [["com.example.other.auth", "TEAM.com.example.other"]])
    }

    /// Before the first unlock the Keychain can't be read, so the launch waits rather than sign the user out.
    @Test(arguments: [false, true])
    func aConfiguredBuildAsksItsPlatformForProtectedData(isAvailable: Bool) async {
        let platform = AppPlatform.test(
            makeSecrets: { _, _ in LockedSecretStore() }, isProtectedDataAvailable: { isAvailable })
        let root = configuredRoot(platform)
        await root.session.auth.start()
        #expect(root.session.auth.state == (isAvailable ? .signedOut(nil) : .starting))
    }

    /// The store is in memory here, and its place is checked in the iPhone app's tests (`IPhoneRootTests`). With a store on
    /// disk, the reads `MailModel.init` makes on the main actor wait on the search index's fill, started just before at a
    /// lower priority, and `scripts/test-modules` fails on that priority inversion (PILLAR-383).
    @Test func aConfiguredBuildKeepsItsFilesInItsPlatformsFolders() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "Root-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        // Each in a folder of its own, so one that is taken from another shows.
        let folders = AppFolders(
            store: nil, draft: folder.appending(path: "a/Kept.json"), attachments: folder.appending(path: "b/Parts"),
            remoteImages: folder.appending(path: "c/Images"))
        let pictures = ["c/Images/kept.image", "c/DomainIcons/kept.image"].map { folder.appending(path: $0) }
        for file in pictures + [folder.appending(path: "a/Kept.json")] {
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("kept".utf8).write(to: file)
        }
        let draft = Draft(id: UUID(), to: "ada@example.com")
        DraftStore(url: folder.appending(path: "a/Kept.json")).save(draft)

        let mail = configuredRoot(.test(folders: { folders })).mail

        #expect(mail.drafts.load(in: mail.store) == draft)
        #expect(FileManager.default.fileExists(atPath: folder.appending(path: "b/Parts").path))
        try await mail.remoteImageCache?.removeAllFiles()
        try await mail.domainIcons?.removeAll()
        for file in pictures { #expect(!FileManager.default.fileExists(atPath: file.path), "\(file.path)") }
    }

    /// A platform with no folder to give works from memory, and never falls back to a folder that lasts.
    @Test func withNoFoldersTheMailIsInMemory() {
        let mail = configuredRoot(.test()).mail
        #expect(mail.store.isUnavailableFallback)
        #expect(mail.remoteImageCache == nil && mail.domainIcons == nil)
    }

    @Test func aCompanysIconIsAskedForOnlyWhenItsPlatformIsOnline() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "Root-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let asked = Mutex(0)
        let root = configuredRoot(.test(
            folders: { AppFolders(store: nil, draft: nil, attachments: nil, remoteImages: folder.appending(path: "Images")) },
            isOnline: { asked.withLock { $0 += 1 }; return false }))
        let icons = try #require(root.mail.domainIcons)
        icons.isActive = true
        icons.inboxChanged()
        for _ in 0..<500 where asked.withLock({ $0 }) == 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(asked.withLock { $0 } > 0)
    }

    @Test func theDeviceIsRegisteredOnlyWhereSignInIsConfigured() {
        func service(_ arguments: [String], _ info: [String: Any], _ environment: [String: String]) -> String? {
            AppEnvironment.makePushService(arguments: arguments, info: info, environment: environment)
                .map { "\(type(of: $0))" }
        }
        #expect(service([], configuredInfo, [:]) == "HTTPMailServiceClient")
        #expect(service([], [:], [:]) == nil)
        #expect(service([], configuredInfo, testHost) == "FakeMailServiceClient")
        #expect(service(["--pillar-fake-auth=signed-in"], configuredInfo, [:]) == "FakeMailServiceClient")
    }
}

/// The Keychain before the first unlock.
private struct LockedSecretStore: SecretStore {
    struct Locked: Error {}
    func read(_ key: String) throws -> Data? { throw Locked() }
    func write(_ data: Data, for key: String) throws { throw Locked() }
    func delete(_ key: String) throws { throw Locked() }
}
