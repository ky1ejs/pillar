#if DEBUG
import Foundation

/// Google Sign-In that answers from a script, for unit tests and for UI tests (selected by a launch argument,
/// see `AppEnvironment`). It never reaches Google. Debug builds only.
@MainActor
final class FakeGoogleSignInClient: GoogleSignInClient {
    static let serverAuthCode = "fake-server-auth-code"
    static let accessToken = "fake-access-token"

    var restoreResult: Result<Bool, GoogleSignInClientError> = .success(false)
    var signInResult: Result<GoogleSignInResult, GoogleSignInClientError> =
        .success(GoogleSignInResult(serverAuthCode: serverAuthCode))
    var accessTokenResult: Result<String, GoogleSignInClientError> = .success(accessToken)

    private(set) var requestedScopes: [[String]] = []
    private(set) var accessTokenRequests = 0
    private(set) var signOutCount = 0
    private(set) var handledURLs: [URL] = []

    init() {}

    func restorePreviousSignIn() async throws(GoogleSignInClientError) -> Bool {
        try restoreResult.get()
    }

    func signIn(scopes: [String]) async throws(GoogleSignInClientError) -> GoogleSignInResult {
        requestedScopes.append(scopes)
        return try signInResult.get()
    }

    func freshAccessToken() async throws(GoogleSignInClientError) -> String {
        accessTokenRequests += 1
        return try accessTokenResult.get()
    }

    func signOut() {
        signOutCount += 1
    }

    func handle(_ url: URL) -> Bool {
        handledURLs.append(url)
        return false
    }
}
#endif
