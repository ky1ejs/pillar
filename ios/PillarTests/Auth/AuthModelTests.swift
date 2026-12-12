import Foundation
import Testing
@testable import Pillar

@MainActor
struct AuthModelTests {
    let google = FakeGoogleSignInClient()
    let secrets = InMemorySecretStore()

    func makeModel(
        service: FakeMailServiceClient = FakeMailServiceClient(),
        secrets: (any SecretStore)? = nil,
        onSignOut: @escaping SignOutHook = {}
    ) -> AuthModel {
        AuthModel(
            setup: .configured(google: google, service: service),
            secrets: secrets ?? self.secrets,
            onSignOut: onSignOut
        )
    }

    func owedCode(in store: any SecretStore) throws -> String? {
        try store.read(AuthModel.owedCodeKey).map { String(decoding: $0, as: UTF8.self) }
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
        #expect(try owedCode(in: secrets) == nil)
    }

    @Test func unreachableServiceStillSignsInAndOwesTheCode() async throws {
        let service = FakeMailServiceClient(answers: [.unreachable])
        let model = makeModel(service: service)
        await model.start()
        await model.signIn()

        #expect(model.state == .signedIn)
        #expect(model.handOff == .owed)
        #expect(try owedCode(in: secrets) == FakeGoogleSignInClient.serverAuthCode)
    }

    @Test func owedCodeIsPostedAgainAtTheNextLaunch() async throws {
        // First launch: the service is down.
        let first = makeModel(service: FakeMailServiceClient(answers: [.unreachable]))
        await first.start()
        await first.signIn()
        #expect(first.handOff == .owed)

        // Next launch, same Keychain: the session restores and the service is back.
        google.restoreResult = .success(true)
        let service = FakeMailServiceClient()
        let next = makeModel(service: service)
        await next.start()

        #expect(next.state == .signedIn)
        #expect(next.handOff == .delivered)
        #expect(await service.postedCodes == [FakeGoogleSignInClient.serverAuthCode])
        #expect(try owedCode(in: secrets) == nil)
    }

    @Test func owedCodeStaysOwedWhileTheServiceIsDown() async throws {
        try secrets.write(Data("owed-code".utf8), for: AuthModel.owedCodeKey)
        google.restoreResult = .success(true)
        let service = FakeMailServiceClient(answers: [.refused(status: 503, reason: "not_configured")])
        let model = makeModel(service: service)
        await model.start()

        #expect(model.handOff == .owed)
        #expect(await service.postedCodes == ["owed-code"])
        #expect(try owedCode(in: secrets) == "owed-code")
    }

    @Test func refusedCodeIsForgottenAndReported() async throws {
        let service = FakeMailServiceClient(answers: [.refused(status: 400, reason: "code_rejected")])
        let model = makeModel(service: service)
        await model.start()
        await model.signIn()

        #expect(model.state == .signedIn)
        guard case .failed(let message) = model.handOff else {
            Issue.record("expected a failed hand-off, got \(model.handOff)")
            return
        }
        #expect(message.contains("code_rejected"))
        #expect(try owedCode(in: secrets) == nil)
    }

    @Test func missingServerCodeIsReported() async {
        google.signInResult = .success(GoogleSignInResult(serverAuthCode: nil))
        let service = FakeMailServiceClient()
        let model = makeModel(service: service)
        await model.start()
        await model.signIn()

        #expect(model.state == .signedIn)
        #expect(model.handOff != .delivered)
        #expect(await service.postedCodes.isEmpty)
    }

    @Test func codeThatCouldNotBeKeptIsNotReportedAsOwed() async {
        let model = makeModel(service: FakeMailServiceClient(answers: [.unreachable]), secrets: FailingSecretStore())
        await model.start()
        await model.signIn()

        #expect(model.state == .signedIn)
        guard case .failed = model.handOff else {
            Issue.record("expected a failed hand-off, got \(model.handOff)")
            return
        }
    }

    @Test func cancelledSignInReturnsToSignedOutQuietly() async {
        google.signInResult = .failure(.cancelled)
        let service = FakeMailServiceClient()
        let model = makeModel(service: service)
        await model.start()
        await model.signIn()

        #expect(model.state == .signedOut(nil))
        #expect(await service.postedCodes.isEmpty)
    }

    @Test func failedSignInShowsAnError() async {
        google.signInResult = .failure(.failed(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet))
        let model = makeModel()
        await model.start()
        await model.signIn()

        guard case .signedOut(.failed(let message)) = model.state else {
            Issue.record("expected the error state, got \(model.state)")
            return
        }
        #expect(message.contains("Couldn't reach Google"))
    }

    // MARK: - Keychain, never UserDefaults (NFR-10)

    @Test func owedCodeGoesToTheKeychainNotUserDefaults() async throws {
        let keychain = KeychainSecretStore(service: "dev.kylejs.pillar.tests.\(UUID().uuidString)")
        defer { try? keychain.delete(AuthModel.owedCodeKey) }
        let model = makeModel(service: FakeMailServiceClient(answers: [.unreachable]), secrets: keychain)
        await model.start()
        await model.signIn()

        #expect(try owedCode(in: keychain) == FakeGoogleSignInClient.serverAuthCode)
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
    }

    @Test func refusedSessionNeedsSignIn() async {
        google.restoreResult = .failure(.needsSignIn)
        let model = makeModel()
        await model.start()
        #expect(model.state == .signedOut(.sessionEnded))
    }

    @Test func restoreThatFailsOtherwiseShowsAnError() async {
        google.restoreResult = .failure(.failed(domain: "com.google.GIDSignIn", code: -1))
        let model = makeModel()
        await model.start()
        guard case .signedOut(.failed) = model.state else {
            Issue.record("expected the error state, got \(model.state)")
            return
        }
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

    @Test func failedRefreshKeepsTheSession() async {
        google.restoreResult = .success(true)
        let offline = GoogleSignInClientError.failed(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)
        google.accessTokenResult = .failure(offline)
        let model = makeModel()
        await model.start()
        await #expect(throws: offline) { try await model.accessToken() }
        #expect(model.state == .signedIn)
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
        #expect(try owedCode(in: secrets) != nil)

        await model.signOut()

        #expect(hookCalls == 1)
        #expect(google.signOutCount == 1)
        #expect(model.state == .signedOut(nil))
        #expect(model.handOff == .idle)
        #expect(try owedCode(in: secrets) == nil)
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
