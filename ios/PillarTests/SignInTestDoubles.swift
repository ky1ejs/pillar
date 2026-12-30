import Foundation
import PillarAuth
import PillarService

/// A mail service the app's tests script and read. `FakeMailServiceClient` keeps its own script to the modules.
actor TestMailService: MailServiceClient {
    struct Device: Equatable {
        var id: String
        var token: String
        var environment: String
    }

    /// Device registrations and removals asked for, in order.
    private(set) var registered: [Device] = []
    private(set) var unregistered: [String] = []
    /// Answers for the next device calls, one each, before they succeed. Nil entries succeed.
    private var deviceAnswers: [MailServiceError?] = []
    private var holdsNextRegistration = false
    private var heldRegistration: CheckedContinuation<Void, Never>?
    private(set) var posts = 0
    private var heldPost: CheckedContinuation<Void, Never>?

    /// Makes the next device calls answer these, in order, before they succeed again.
    func failNextDeviceCalls(_ answers: [MailServiceError?]) {
        deviceAnswers = answers
    }

    /// Makes the next `registerDevice` wait, in flight, until `releaseRegistration()`; it then succeeds.
    func holdNextRegistration() {
        holdsNextRegistration = true
    }

    /// Whether a `registerDevice` is waiting in flight.
    var isHoldingARegistration: Bool { heldRegistration != nil }

    func releaseRegistration() {
        heldRegistration?.resume()
        heldRegistration = nil
    }

    func registerDevice(id: String, token: String, environment: String) async throws(MailServiceError) {
        registered.append(Device(id: id, token: token, environment: environment))
        if holdsNextRegistration {
            holdsNextRegistration = false
            await withCheckedContinuation { heldRegistration = $0 }
            return
        }
        if !deviceAnswers.isEmpty, let answer = deviceAnswers.removeFirst() { throw answer }
    }

    func unregisterDevice(id: String) async throws(MailServiceError) {
        unregistered.append(id)
        if !deviceAnswers.isEmpty, let answer = deviceAnswers.removeFirst() { throw answer }
    }

    /// The first post can't reach the service. The next waits, in flight, until `releasePost()`, and succeeds.
    func postAuthCode(_ code: String) async throws(MailServiceError) {
        posts += 1
        if posts == 1 { throw .unreachable }
        await withCheckedContinuation { heldPost = $0 }
    }

    /// Whether a post is waiting in flight.
    var isHoldingAPost: Bool { heldPost != nil }

    func releasePost() {
        heldPost?.resume()
        heldPost = nil
    }

    func authStatus() async throws(MailServiceError) -> ServiceAuthStatus { throw .unreachable }
}

extension AuthModel {
    /// Sign-in on the fakes, with a kept session that `start()` restores.
    static func withKeptSession(onSignOut: @escaping SignOutHook) -> AuthModel {
        let google = FakeGoogleSignInClient()
        google.restoreResult = .success(true)
        let secrets = InMemorySecretStore()
        secrets.keepSession()
        return AuthModel(
            setup: .configured(google: google, service: FakeMailServiceClient()), secrets: secrets, onSignOut: onSignOut)
    }
}

/// The fake Google client with a kept session, whose restore waits until `release()`.
@MainActor
final class HeldRestoreGoogle: GoogleSignInClient {
    private let fake = FakeGoogleSignInClient()
    private var held: CheckedContinuation<Void, Never>?

    init() {
        fake.restoreResult = .success(true)
    }

    var isHolding: Bool { held != nil }

    func release() {
        held?.resume()
        held = nil
    }

    func restorePreviousSignIn() async throws(GoogleSignInClientError) -> Bool {
        await withCheckedContinuation { held = $0 }
        return try await fake.restorePreviousSignIn()
    }

    func signIn(scopes: [String], hint: String?) async throws(GoogleSignInClientError) -> GoogleSignInResult {
        try await fake.signIn(scopes: scopes, hint: hint)
    }

    func addScopes(_ scopes: [String]) async throws(GoogleSignInClientError) -> GoogleSignInResult {
        try await fake.addScopes(scopes)
    }

    func freshAccessToken() async throws(GoogleSignInClientError) -> String { try await fake.freshAccessToken() }
    var currentAccount: GoogleAccount? { fake.currentAccount }
    var grantedScopes: [String]? { fake.grantedScopes }
    func signOut() { fake.signOut() }
    func handle(_ url: URL) -> Bool { fake.handle(url) }
}

/// A wait the test ends: `wait()` returns once `open()` is called.
@MainActor
final class HookGate {
    private var waiter: CheckedContinuation<Void, Never>?
    var isWaiting: Bool { waiter != nil }
    func wait() async { await withCheckedContinuation { waiter = $0 } }
    func open() {
        waiter?.resume()
        waiter = nil
    }
}
