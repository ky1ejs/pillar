import Foundation

/// Lets one call at a time into the Google client. GoogleSignIn 10.1.0 keeps one pending answer
/// (`GIDSignIn._currentOptions`, set by every sign-in and restore in `signInWithOptions`): a sign-in or restore
/// started while another is out takes it, and the earlier call never answers. `AuthModel` wraps the client it is
/// given in this, so every sign-in, Link, restore and token refresh starts only once the call before it has
/// answered, and a token refresh asked for while another is queued or out shares that one's answer.
///
/// `signOut()`, `handle(_:)` and `currentAccount` pass straight through. They are synchronous, and none sets the
/// pending answer: `GIDSignIn.signOut` clears the current user and the Keychain only, and `handle(_:)` is how the
/// sheet that is out receives its answer, so it can't wait behind that sheet.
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
    /// The token refresh queued or out, if any. A new refresh call shares its answer.
    private var sharedRefresh: Task<Result<String, GoogleSignInClientError>, Never>?

    init(_ client: any GoogleSignInClient) {
        self.client = client
    }

    var currentAccount: GoogleAccount? { client.currentAccount }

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

    func freshAccessToken() async throws(GoogleSignInClientError) -> String {
        if let shared = sharedRefresh { return try await shared.value.get() }
        let refresh = Task { @MainActor [self] in
            let answer = await enqueue { [self] () async -> Result<String, GoogleSignInClientError> in
                do throws(GoogleSignInClientError) {
                    return .success(try await client.freshAccessToken())
                } catch {
                    return .failure(error)
                }
            }
            sharedRefresh = nil
            return answer
        }
        sharedRefresh = refresh
        return try await refresh.value.get()
    }

    func signOut() {
        client.signOut()
    }

    func handle(_ url: URL) -> Bool {
        client.handle(url)
    }

    /// Runs `call` once every call queued before it has answered.
    private func enqueue<Value: Sendable>(
        _ call: @escaping @MainActor @Sendable () async -> Result<Value, GoogleSignInClientError>
    ) async -> Result<Value, GoogleSignInClientError> {
        let previous = tail
        let task = Task { @MainActor in
            await previous?.value
            return await call()
        }
        tail = Task { @MainActor in _ = await task.value }
        return await task.value
    }
}
