import Foundation
import Synchronization
import Testing
@testable import Pillar

/// A clock whose sleeps return at once, moving its time on by the slept duration (or by a set step).
final class TestClock: Sendable {
    private let time = Mutex(Date(timeIntervalSince1970: 1_800_000_000))
    private let sleepStep: TimeInterval?
    private let sleeps = Mutex(0)

    init(sleepStep: TimeInterval? = nil) {
        self.sleepStep = sleepStep
    }

    var now: Date { time.withLock { $0 } }
    var sleepCount: Int { sleeps.withLock { $0 } }

    func advance(by seconds: TimeInterval) {
        time.withLock { $0 += seconds }
    }

    var clock: AuthClock {
        AuthClock(now: { self.now }, sleep: { duration in
            try Task.checkCancellation()
            self.sleeps.withLock { $0 += 1 }
            self.advance(by: self.sleepStep ?? TimeInterval(duration.components.seconds))
        })
    }
}

@MainActor
struct AuthModelTests {
    let google = FakeGoogleSignInClient()
    let secrets = InMemorySecretStore()
    let time = TestClock()

    static let offline = GoogleSignInClientError.unavailable(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)

    func makeModel(
        service: FakeMailServiceClient = FakeMailServiceClient(),
        secrets: (any SecretStore)? = nil,
        clock: TestClock? = nil,
        onSignOut: @escaping SignOutHook = {}
    ) -> AuthModel {
        AuthModel(
            setup: .configured(google: google, service: service),
            secrets: secrets ?? self.secrets,
            clock: (clock ?? time).clock,
            onSignOut: onSignOut
        )
    }

    func owed(in store: any SecretStore) throws -> OwedCode? {
        try store.read(AuthModel.owedCodeKey).map { try JSONDecoder().decode(OwedCode.self, from: $0) }
    }

    func keepOwed(_ code: String, issuedSecondsAgo age: TimeInterval) throws {
        let owed = OwedCode(code: code, issuedAt: time.now.addingTimeInterval(-age))
        try secrets.write(try JSONEncoder().encode(owed), for: AuthModel.owedCodeKey)
    }

    func expectNotLinked(_ model: AuthModel, containing text: String? = nil) {
        guard case .notLinked(let reason) = model.handOff else {
            Issue.record("expected the service not linked, got \(model.handOff)")
            return
        }
        if let text { #expect(reason.contains(text), "reason: \(reason)") }
    }

    // MARK: - Scopes

    @Test func requestsExactlyGmailModify() {
        // NFR-11: the service refuses a grant with any wider scope. Sign-in's own (openid, email, profile) come
        // from the SDK, not from this list.
        #expect(AuthScopes.requested == ["https://www.googleapis.com/auth/gmail.modify"])
    }

    @Test func signInAsksForTheRequestedScopes() async {
        let model = makeModel()
        await model.start()
        await model.signIn()
        #expect(google.requestedScopes == [["https://www.googleapis.com/auth/gmail.modify"]])
    }

    // MARK: - Sign-in and the hand-off

    @Test func signInPostsTheServerCodeAndForgetsIt() async throws {
        let service = FakeMailServiceClient()
        let model = makeModel(service: service)
        await model.start()
        await model.signIn()

        #expect(model.state == .signedIn)
        #expect(model.handOff == .delivered)
        #expect(await service.postedCodes == [FakeGoogleSignInClient.serverAuthCode])
        #expect(try owed(in: secrets) == nil)
    }

    @Test func unreachableServiceStillSignsInAndOwesTheCodeWithItsAge() async throws {
        let service = FakeMailServiceClient(answers: [.unreachable])
        let model = makeModel(service: service)
        await model.start()
        await model.signIn()
        model.retryTask?.cancel()

        #expect(model.state == .signedIn)
        #expect(model.handOff == .owed)
        #expect(try owed(in: secrets) == OwedCode(code: FakeGoogleSignInClient.serverAuthCode, issuedAt: time.now))
    }

    @Test func owedCodeIsRetriedWhileTheAppRuns() async throws {
        let service = FakeMailServiceClient(answers: [.unreachable, .unreachable, nil])
        let model = makeModel(service: service)
        await model.start()
        await model.signIn()
        #expect(model.handOff == .owed)

        await model.retryTask?.value

        #expect(model.handOff == .delivered)
        #expect(await service.postedCodes.count == 3)
        #expect(time.sleepCount == 2)
        #expect(try owed(in: secrets) == nil)
        #expect(model.retryTask == nil)
    }

    @Test func retriesStopAndDropTheCodeOnceItExpires() async throws {
        // Each wait moves the clock on 4 minutes: the third retry finds the code 12 minutes old.
        let slow = TestClock(sleepStep: 4 * 60)
        let service = FakeMailServiceClient(answers: [.unreachable])
        let model = makeModel(service: service, clock: slow)
        await model.start()
        await model.signIn()
        await model.retryTask?.value

        expectNotLinked(model, containing: "expired")
        #expect(await service.postedCodes.count == 3) // at sign-in, after 4 and after 8 minutes
        #expect(try owed(in: secrets) == nil)
        #expect(model.state == .signedIn)
    }

    @Test func retriesGiveUpAfterTheLastDelayAndForegroundTriesAgain() async throws {
        let service = FakeMailServiceClient(answers: [.unreachable])
        let model = makeModel(service: service, clock: TestClock(sleepStep: 1))
        await model.start()
        await model.signIn()
        await model.retryTask?.value

        #expect(model.handOff == .owed)
        #expect(await service.postedCodes.count == 1 + AuthModel.retryDelays.count)
        #expect(model.retryTask == nil)

        await model.resume()
        model.retryTask?.cancel()
        #expect(await service.postedCodes.count == 2 + AuthModel.retryDelays.count)
    }

    @Test func foregroundPostsAnOwedCode() async throws {
        google.restoreResult = .success(true)
        let service = FakeMailServiceClient(answers: [.unreachable, nil])
        let model = makeModel(service: service)
        await model.start() // nothing owed yet
        try keepOwed("owed-code", issuedSecondsAgo: 60)

        await model.resume()

        #expect(model.handOff == .delivered || model.handOff == .owed)
        await model.retryTask?.value
        #expect(model.handOff == .delivered)
        #expect(await service.postedCodes.first == "owed-code")
    }

    @Test func owedCodeIsPostedAgainAtTheNextLaunch() async throws {
        try keepOwed(FakeGoogleSignInClient.serverAuthCode, issuedSecondsAgo: 120)
        google.restoreResult = .success(true)
        let service = FakeMailServiceClient()
        let next = makeModel(service: service)
        await next.start()

        #expect(next.state == .signedIn)
        #expect(next.handOff == .delivered)
        #expect(await service.postedCodes == [FakeGoogleSignInClient.serverAuthCode])
        #expect(try owed(in: secrets) == nil)
    }

    @Test func expiredOwedCodeIsDroppedWithoutBeingPosted() async throws {
        try keepOwed("old-code", issuedSecondsAgo: AuthModel.owedCodeMaxAge + 1)
        google.restoreResult = .success(true)
        let service = FakeMailServiceClient()
        let model = makeModel(service: service)
        await model.start()

        #expect(await service.postedCodes.isEmpty)
        #expect(try owed(in: secrets) == nil)
        expectNotLinked(model, containing: "expired")
        #expect(model.state == .signedIn) // mail still works (FR-38)
    }

    @Test func owedCodeMaxAgeIsTenMinutes() {
        #expect(AuthModel.owedCodeMaxAge == 600)
        let total = AuthModel.retryDelays.reduce(Duration.zero, +)
        #expect(total < .seconds(600))
    }

    @Test func owedCodeStaysOwedWhileTheServiceIsDown() async throws {
        try keepOwed("owed-code", issuedSecondsAgo: 30)
        google.restoreResult = .success(true)
        let service = FakeMailServiceClient(answers: [.refused(status: 503, reason: "not_configured")])
        let model = makeModel(service: service)
        await model.start()
        model.retryTask?.cancel()

        #expect(model.handOff == .owed)
        #expect(await service.postedCodes == ["owed-code"])
        #expect(try owed(in: secrets)?.code == "owed-code")
    }

    @Test func refusedCodeIsForgottenAndTheServiceIsNotLinked() async throws {
        let service = FakeMailServiceClient(answers: [.refused(status: 400, reason: "code_rejected")])
        let model = makeModel(service: service)
        await model.start()
        await model.signIn()

        #expect(model.state == .signedIn)
        expectNotLinked(model, containing: "code_rejected")
        #expect(try owed(in: secrets) == nil)
    }

    @Test func missingServerCodeLeavesTheServiceNotLinked() async {
        google.signInResult = .success(GoogleSignInResult(serverAuthCode: nil))
        let service = FakeMailServiceClient()
        let model = makeModel(service: service)
        await model.start()
        await model.signIn()

        #expect(model.state == .signedIn)
        expectNotLinked(model)
        #expect(await service.postedCodes.isEmpty)
    }

    @Test func codeThatCouldNotBeKeptIsNotReportedAsOwed() async {
        let model = makeModel(service: FakeMailServiceClient(answers: [.unreachable]), secrets: FailingSecretStore())
        await model.start()
        await model.signIn()

        #expect(model.state == .signedIn)
        expectNotLinked(model)
        #expect(model.retryTask == nil)
    }

    // MARK: - A replayed code (409)

    @Test func replayAfterATimedOutPostCountsAsReceivedWhenTheServiceIsSignedIn() async throws {
        // The first post timed out after the service had started the exchange; the retry gets 409.
        let service = FakeMailServiceClient(
            answers: [.unreachable, .refused(status: 409, reason: "code_already_used")],
            status: .success(ServiceAuthStatus(configured: true, signedIn: true))
        )
        let model = makeModel(service: service)
        await model.start()
        await model.signIn()
        await model.retryTask?.value

        #expect(model.handOff == .delivered)
        #expect(await service.statusRequests == 1)
        #expect(try owed(in: secrets) == nil)
    }

    @Test func replayWhenTheServiceIsSignedOutIsNotLinked() async throws {
        let service = FakeMailServiceClient(
            answers: [.refused(status: 409, reason: "code_already_used")],
            status: .success(ServiceAuthStatus(configured: true, signedIn: false))
        )
        let model = makeModel(service: service)
        await model.start()
        await model.signIn()

        expectNotLinked(model, containing: "already seen")
        #expect(try owed(in: secrets) == nil)
    }

    @Test func replayWithUnreadableStatusIsNotLinked() async {
        let service = FakeMailServiceClient(
            answers: [.refused(status: 409, reason: "code_already_used")],
            status: .failure(.unreachable)
        )
        let model = makeModel(service: service)
        await model.start()
        await model.signIn()

        expectNotLinked(model, containing: "status")
    }

    // MARK: - Linking the service again

    @Test func linkServiceGetsAFreshCodeInteractively() async throws {
        let service = FakeMailServiceClient(answers: [.refused(status: 400, reason: "code_rejected"), nil])
        let model = makeModel(service: service)
        await model.start()
        await model.signIn()
        expectNotLinked(model)

        await model.linkService()

        #expect(google.requestedScopes.count == 2)
        #expect(model.handOff == .delivered)
        #expect(model.state == .signedIn)
        #expect(await service.postedCodes.count == 2)
    }

    @Test func cancelledLinkLeavesTheServiceNotLinked() async {
        let model = makeModel(service: FakeMailServiceClient(answers: [.refused(status: 400, reason: "code_rejected")]))
        await model.start()
        await model.signIn()
        google.signInResult = .failure(.cancelled)

        await model.linkService()

        expectNotLinked(model, containing: "code_rejected")
        #expect(model.state == .signedIn)
    }

    @Test func linkServiceDoesNothingWhileLinked() async {
        let model = makeModel()
        await model.start()
        await model.signIn()
        await model.linkService()
        #expect(google.requestedScopes.count == 1)
    }

    // MARK: - Sign-in errors

    @Test func cancelledSignInReturnsToSignedOutQuietly() async {
        google.signInResult = .failure(.cancelled)
        let service = FakeMailServiceClient()
        let model = makeModel(service: service)
        await model.start()
        await model.signIn()

        #expect(model.state == .signedOut(nil))
        #expect(await service.postedCodes.isEmpty)
    }

    @Test func offlineSignInShowsAnError() async {
        google.signInResult = .failure(Self.offline)
        let model = makeModel()
        await model.start()
        await model.signIn()

        guard case .signedOut(.failed(let message)) = model.state else {
            Issue.record("expected the error state, got \(model.state)")
            return
        }
        #expect(message.contains("Couldn't reach Google"))
    }

    @Test func otherSignInFailureShowsAnError() async {
        google.signInResult = .failure(.failed(domain: "com.google.GIDSignIn", code: -1))
        let model = makeModel()
        await model.start()
        await model.signIn()
        guard case .signedOut(.failed(let message)) = model.state else {
            Issue.record("expected the error state, got \(model.state)")
            return
        }
        #expect(message.contains("didn't finish"))
    }

    // MARK: - Keychain, never UserDefaults (NFR-10)

    @Test func owedCodeGoesToTheKeychainNotUserDefaults() async throws {
        let keychain = KeychainSecretStore(service: "dev.kylejs.pillar.tests.\(UUID().uuidString)")
        defer { try? keychain.delete(AuthModel.owedCodeKey) }
        let model = makeModel(service: FakeMailServiceClient(answers: [.unreachable]), secrets: keychain)
        await model.start()
        await model.signIn()
        model.retryTask?.cancel()

        #expect(try owed(in: keychain)?.code == FakeGoogleSignInClient.serverAuthCode)
        let defaults = UserDefaults.standard.dictionaryRepresentation()
        let leaked = defaults.filter { "\($0.value)".contains(FakeGoogleSignInClient.serverAuthCode) }
        #expect(leaked.isEmpty)
    }

    // MARK: - Restoring the session

    @Test func notConfiguredSaysSoAndIgnoresSignIn() async {
        let problem = ConfigProblem.missing(setting: AppConfig.Setting.clientID)
        let model = AuthModel(setup: .notConfigured(problem), secrets: secrets, onSignOut: {})
        await model.start()
        await model.signIn()
        #expect(model.state == .notConfigured(problem))
    }

    @Test func restoredSessionIsSignedIn() async {
        google.restoreResult = .success(true)
        let model = makeModel()
        await model.start()
        #expect(model.state == .signedIn)
        #expect(model.handOff == .idle)
    }

    @Test func noPreviousSessionIsSignedOut() async {
        let model = makeModel()
        await model.start()
        #expect(model.state == .signedOut(nil))
        #expect(!model.isSignedIn)
    }

    @Test func revokedGrantAtLaunchSignsOut() async {
        google.restoreResult = .failure(.needsSignIn)
        let model = makeModel()
        await model.start()
        #expect(model.state == .signedOut(.sessionEnded))
        await #expect(throws: AuthError.needsSignIn) { try await model.accessToken() }
    }

    @Test func offlineLaunchStaysSignedInThenRecovers() async throws {
        // Restore fails for lack of network: the session stands, and the main view shows.
        google.restoreResult = .failure(Self.offline)
        google.accessTokenResult = .failure(Self.offline)
        let model = makeModel()
        await model.start()
        #expect(model.state == .signedInCantRefresh)
        #expect(model.isSignedIn)

        // Still offline: the token provider says so, without asking for a sign-in.
        await #expect(throws: AuthError.cannotRefreshNow) { try await model.accessToken() }
        #expect(model.state == .signedInCantRefresh)

        // The network returns: resume() refreshes and the session is whole again.
        google.accessTokenResult = .success(FakeGoogleSignInClient.accessToken)
        await model.resume()
        #expect(model.state == .signedIn)
        #expect(try await model.accessToken() == FakeGoogleSignInClient.accessToken)
    }

    @Test func offlineLaunchThenRevokedGrantSignsOut() async {
        google.restoreResult = .failure(Self.offline)
        google.accessTokenResult = .failure(.needsSignIn)
        let model = makeModel()
        await model.start()
        #expect(model.state == .signedInCantRefresh)

        await model.resume()

        #expect(model.state == .signedOut(.sessionEnded))
    }

    @Test func unknownRestoreErrorKeepsTheSession() async {
        // Only an error that says the grant is gone signs out.
        google.restoreResult = .failure(.failed(domain: "com.google.GIDSignIn", code: -1))
        let model = makeModel()
        await model.start()
        #expect(model.state == .signedInCantRefresh)
    }

    // MARK: - Access tokens

    @Test func accessTokenComesFromTheSDK() async throws {
        google.restoreResult = .success(true)
        let model = makeModel()
        await model.start()
        #expect(try await model.accessToken() == FakeGoogleSignInClient.accessToken)
        #expect(google.accessTokenRequests == 1)
    }

    @Test func accessTokenNeedsSignInWhenSignedOut() async {
        let model = makeModel()
        await model.start()
        await #expect(throws: AuthError.needsSignIn) { try await model.accessToken() }
        #expect(google.accessTokenRequests == 0)
    }

    @Test func refusedRefreshSignsOutAndNeedsSignIn() async {
        google.restoreResult = .success(true)
        google.accessTokenResult = .failure(.needsSignIn)
        let model = makeModel()
        await model.start()
        await #expect(throws: AuthError.needsSignIn) { try await model.accessToken() }
        #expect(model.state == .signedOut(.sessionEnded))
    }

    @Test func offlineRefreshKeepsTheSession() async {
        google.restoreResult = .success(true)
        google.accessTokenResult = .failure(Self.offline)
        let model = makeModel()
        await model.start()
        await #expect(throws: AuthError.cannotRefreshNow) { try await model.accessToken() }
        #expect(model.state == .signedInCantRefresh)
        #expect(model.isSignedIn)
    }

    @Test func modelIsAnAccessTokenProvider() async throws {
        google.restoreResult = .success(true)
        let model = makeModel()
        await model.start()
        let provider: any AccessTokenProvider = model
        #expect(try await provider.accessToken() == FakeGoogleSignInClient.accessToken)
    }

    // MARK: - Sign-out

    @Test func signOutForgetsTheSessionAndCallsTheHook() async throws {
        var hookCalls = 0
        let model = makeModel(service: FakeMailServiceClient(answers: [.unreachable]), onSignOut: { hookCalls += 1 })
        await model.start()
        await model.signIn()
        #expect(try owed(in: secrets) != nil)
        #expect(model.retryTask != nil)

        await model.signOut()

        #expect(hookCalls == 1)
        #expect(google.signOutCount == 1)
        #expect(model.state == .signedOut(nil))
        #expect(model.handOff == .idle)
        #expect(model.retryTask == nil)
        #expect(try owed(in: secrets) == nil)
    }

    @Test func urlsGoToTheSDK() {
        let model = makeModel()
        let url = URL(string: "com.googleusercontent.apps.example:/oauth2redirect")!
        model.handle(url)
        #expect(google.handledURLs == [url])
    }
}

/// A secret store whose writes fail, as a locked Keychain's would.
struct FailingSecretStore: SecretStore {
    func read(_ key: String) throws -> Data? { nil }
    func write(_ data: Data, for key: String) throws { throw KeychainError(status: errSecInteractionNotAllowed) }
    func delete(_ key: String) throws {}
}
