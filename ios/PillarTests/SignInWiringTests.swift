import Foundation
import GRDB
import MailFeature
import PillarAuth
import PillarAuthLive
import PillarService
import PillarStore
import PillarSync
import Synchronization
import Testing
@testable import Pillar

/// Sign-in with the parts of the app it drives: the mail store its sign-out empties, and the push registration.
/// `AuthModelTests`, in PillarAuth's tests, has sign-in alone.
@MainActor
struct SignInWiringTests {
    @Test func networkReturnRetriesDeviceRegistrationWhileKeychainIsUnreadable() async throws {
        let service = TestMailService()
        let google = FakeGoogleSignInClient()
        google.restoreResult = .success(true)
        let secrets = UnreadableSecretStore()
        let auth = AuthModel(
            setup: .configured(google: google, service: service), secrets: secrets, onSignOut: {})
        await auth.start()
        try #require(auth.isSignedIn && auth.isWaitingForKeychain)
        let suite = "NetworkReturnPush-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let push = PushRegistration(service: service, defaults: defaults, environment: .sandbox,
                                    startRegistering: {}, stopRegistering: {})
        await push.signedIn().value
        await service.failNextDeviceCalls([.unreachable])
        await push.didReceive(token: Data([0xab])).value
        let syncer = ScriptedSyncer()
        let mail = MailModel(store: try MailStore.inMemory(), syncer: syncer)
        var update: NetworkMonitor.PathUpdate?
        let monitor = PillarApp.makeNetworkMonitor(session: AppSession(auth: auth), mail: mail, push: push,
                                                   watchPaths: { update = $0; return {} })
        defer { withExtendedLifetime(monitor) {} }
        let emit = try #require(update)
        emit(false)
        emit(true)
        let deadline = ContinuousClock.now + .seconds(5)
        while await service.registered.count < 2, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await service.registered.map(\.token) == ["ab", "ab"])
        #expect(auth.isWaitingForKeychain)
        #expect(syncer.calls == 0)
        // This launch has loaded no owed code, so it has no retry scheduled: only the network's return can post one.
        let kept = InMemorySecretStore()
        kept.keepSession()
        try kept.write(Data(#"{"code":"owed","issuedAt":\#(Date.now.timeIntervalSinceReferenceDate)}"#.utf8),
                       for: "owed-server-auth-code")
        secrets.kept.withLock { $0 = kept }
        emit(false)
        emit(true)
        let postDeadline = ContinuousClock.now + .seconds(30)
        while await service.posts == 0, ContinuousClock.now < postDeadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await service.posts > 0)
    }

    @Test(arguments: [false, true])
    func failedSignOutWipeIsRetriedBeforeTheStoreCanBeReused(launchFallsBackToMemory: Bool) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "Mail.sqlite")
        let store = try MailStore(url: url)
        let mail = MailModel(store: store, syncer: ScriptedSyncer())
        let secrets = InMemorySecretStore()
        func makeModel(onSignOut: @escaping SignOutHook) -> AuthModel {
            // As after a relaunch: the SDK has no session.
            AuthModel(setup: .configured(google: FakeGoogleSignInClient(), service: FakeMailServiceClient()),
                      secrets: secrets, onSignOut: onSignOut)
        }
        func cleanupIsPending() throws -> Bool {
            let kept = try #require(try secrets.read("session-record"))
            let record = try #require(try JSONSerialization.jsonObject(with: kept) as? [String: Any])
            return record["cleanupPending"] as? Bool == true
        }
        let first = makeModel(onSignOut: { try await mail.eraseAll() })
        await first.start()
        await first.signIn()
        let mime = Data("Fixture message".utf8)
        #expect(try store.insertOutgoingSend(
            draftID: UUID(), messageID: "<fixture@example.com>", threadID: nil,
            mime: mime, session: store.outgoingSessionMark()))
        let injector = try DatabaseQueue(path: url.path(percentEncoded: false))
        try await injector.write { db in
            try db.execute(sql: """
                CREATE TRIGGER rejectWipe BEFORE DELETE ON outgoingSend
                BEGIN SELECT RAISE(ABORT, 'injected sign-out failure'); END
                """)
        }

        await first.signOut()

        #expect(!first.isSignedIn)
        #expect(try cleanupIsPending())
        #expect(try await store.reader.read { try Data.fetchOne($0, sql: "SELECT mime FROM outgoingSend") } == mime)

        if launchFallsBackToMemory {
            let fallback = AppEnvironment.mail(
                storeURL: folder, client: GmailClient(tokens: first),
                attachmentsFolder: folder.appending(path: "Attachments"), draftURL: folder.appending(path: "Draft.json"))
            #expect(fallback.store.isUnavailableFallback)
            let failedLaunch = makeModel(onSignOut: { try await fallback.eraseAll() })
            #expect(!failedLaunch.canShowCachedMailAtLaunch)
            await failedLaunch.start()
            await failedLaunch.signIn()
            #expect(!failedLaunch.isSignedIn)
            #expect(try cleanupIsPending())
            #expect(try await store.reader.read { try Data.fetchOne($0, sql: "SELECT mime FROM outgoingSend") } == mime)
        }
        let reopened = try MailStore(url: url)
        let reopenedMail = MailModel(store: reopened, syncer: ScriptedSyncer())
        let second = makeModel(onSignOut: { try await reopenedMail.eraseAll() })
        #expect(!second.canShowCachedMailAtLaunch)
        await second.start()
        await second.signIn()
        #expect(!second.isSignedIn)
        #expect(try cleanupIsPending())

        try await injector.write { try $0.execute(sql: "DROP TRIGGER rejectWipe") }
        await second.signIn()

        #expect(second.isSignedIn)
        #expect(try await reopened.reader.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM outgoingSend") } == 0)
    }
}

/// A secret store that can't be read until `kept` is set, as the Keychain before the first unlock.
private final class UnreadableSecretStore: SecretStore {
    struct Locked: Error {}
    let kept = Mutex<InMemorySecretStore?>(nil)
    private func unlocked() throws -> InMemorySecretStore { try kept.withLock { $0 } ?? { throw Locked() }() }
    func read(_ key: String) throws -> Data? { try unlocked().read(key) }
    func write(_ data: Data, for key: String) throws { try unlocked().write(data, for: key) }
    func delete(_ key: String) throws { try unlocked().delete(key) }
}
