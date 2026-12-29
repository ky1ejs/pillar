import Foundation

/// Lets one call at a time into the Google client. GoogleSignIn 10.1.0 keeps one pending answer
/// (`GIDSignIn._currentOptions`, set by every sign-in and restore in `signInWithOptions`): a sign-in or restore
/// started while another is out takes it, and the earlier call never answers. `AuthModel` wraps the client it is
/// given in this, so every sign-in, Link, add-scopes sheet, restore and token refresh starts only once the call
/// before it has answered, and a token refresh asked for while another is queued or out shares that one's answer.
///
/// `handle(_:)`, `currentAccount` and `grantedScopes` pass straight through. They are synchronous, and none sets the
/// pending answer: `handle(_:)` is how the sheet that is out receives its answer, so it can't wait behind that sheet.
///
/// `signOut()` ends what is queued. It signs the client out at once, and every call queued before it that hasn't
/// reached the client yet answers `cancelled` without reaching it: a Link or sign-in queued then never shows
/// Google's sheet, and a queued restore or refresh never restores the ended session. A call already out can't be
/// stopped, and a restore that answers after the sign-out saves the session back (`GIDSignIn` saves the auth
/// state it read at its start), so the sign-out is also queued behind the calls still to answer, and runs before
/// any call queued after it. A refresh shared before the sign-out isn't shared with a caller after it.
///
/// Each call runs in a task of its own, so a caller that is cancelled, or stops waiting, doesn't stop the queue:
/// the call still runs to its answer and the next one starts after it. Nothing here is left set by a call that
/// throws, since a thrown answer is returned as a `Result`.
@MainActor
final class SerialGoogleClient: GoogleSignInClient {
    /// The client every call goes to.
    let client: any GoogleSignInClient
    /// The last call queued. The next one starts once it has answered.
    private var tail: Task<Void, Never>?
    /// Calls queued or out that haven't answered yet.
    private var unanswered = 0
    /// Bumped by each sign-out. A call queued in an earlier era doesn't reach the client.
    private var era = 0
    /// The token refresh queued or out, if any. A new refresh call in the same era shares its answer.
    private var sharedRefresh: Task<Result<String, GoogleSignInClientError>, Never>?

    init(_ client: any GoogleSignInClient) {
        self.client = client
    }

    var currentAccount: GoogleAccount? { client.currentAccount }

    var grantedScopes: [String]? { client.grantedScopes }

    func restorePreviousSignIn() async throws(GoogleSignInClientError) -> Bool {
        try await enqueue { [self] () async -> Result<Bool, GoogleSignInClientError> in
            do throws(GoogleSignInClientError) {
                return .success(try await client.restorePreviousSignIn())
            } catch {
                return .failure(error)
            }
        }.get()
    }

    func signIn(scopes: [String], hint: String?) async throws(GoogleSignInClientError) -> GoogleSignInResult {
        try await enqueue { [self] () async -> Result<GoogleSignInResult, GoogleSignInClientError> in
            do throws(GoogleSignInClientError) {
                return .success(try await client.signIn(scopes: scopes, hint: hint))
            } catch {
                return .failure(error)
            }
        }.get()
    }

    func addScopes(_ scopes: [String]) async throws(GoogleSignInClientError) -> GoogleSignInResult {
        try await enqueue { [self] () async -> Result<GoogleSignInResult, GoogleSignInClientError> in
            do throws(GoogleSignInClientError) {
                return .success(try await client.addScopes(scopes))
            } catch {
                return .failure(error)
            }
        }.get()
    }

    func freshAccessToken() async throws(GoogleSignInClientError) -> String {
        if let shared = sharedRefresh { return try await shared.value.get() }
        let refreshEra = era
        let refresh = schedule { [self] () async -> Result<String, GoogleSignInClientError> in
            do throws(GoogleSignInClientError) {
                return .success(try await client.freshAccessToken())
            } catch {
                return .failure(error)
            }
        }
        sharedRefresh = refresh
        let answer = await refresh.value
        // A sign-out since has dropped this one already; a refresh after it may be shared now.
        if era == refreshEra { sharedRefresh = nil }
        return try answer.get()
    }

    func signOut() {
        client.signOut()
        era += 1
        sharedRefresh = nil
        guard unanswered > 0 else { return }
        // A call already out may save the session back when it answers: sign out again once it has.
        _ = schedule { [client] () async -> Result<Void, GoogleSignInClientError> in
            client.signOut()
            return .success(())
        }
    }

    func handle(_ url: URL) -> Bool {
        client.handle(url)
    }

    private func enqueue<Value: Sendable>(
        _ call: @escaping @MainActor @Sendable () async -> Result<Value, GoogleSignInClientError>
    ) async -> Result<Value, GoogleSignInClientError> {
        await schedule(call).value
    }

    /// Queues `call` at once, to run once every call queued before it has answered. If a sign-out comes first,
    /// it answers `cancelled` without running.
    private func schedule<Value: Sendable>(
        _ call: @escaping @MainActor @Sendable () async -> Result<Value, GoogleSignInClientError>
    ) -> Task<Result<Value, GoogleSignInClientError>, Never> {
        let previous = tail
        let callEra = era
        unanswered += 1
        let task = Task { @MainActor [self] () async -> Result<Value, GoogleSignInClientError> in
            await previous?.value
            defer { unanswered -= 1 }
            guard callEra == era else { return .failure(GoogleSignInClientError.cancelled) }
            return await call()
        }
        tail = Task { @MainActor in _ = await task.value }
        return task
    }
}
