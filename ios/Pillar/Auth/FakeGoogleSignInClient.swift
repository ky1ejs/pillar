#if DEBUG
import Foundation

/// Google Sign-In that answers from a script, for unit tests and for UI tests (selected by a launch argument,
/// see `AppEnvironment`). It never reaches Google. Debug builds only.
///
/// Like the SDK, it keeps one session: a sign-in replaces it with the account picked, and `currentAccount` is
/// set by a restore, by a sign-in, and by a token refresh after a restore that couldn't reach Google.
@MainActor
final class FakeGoogleSignInClient: GoogleSignInClient {
    static let serverAuthCode = "fake-server-auth-code"
    static let accessToken = "fake-access-token"
    static let account = GoogleAccount(userID: "fake-user-pat", email: "pat@example.com")
    static let otherAccount = GoogleAccount(userID: "fake-user-sam", email: "sam@example.com")

    var restoreResult: Result<Bool, GoogleSignInClientError> = .success(false)
    var signInResult: Result<GoogleSignInResult, GoogleSignInClientError> =
        .success(GoogleSignInResult(serverAuthCode: serverAuthCode, account: account))
    var accessTokenResult: Result<String, GoogleSignInClientError> = .success(accessToken)
    /// The account of the session the SDK keeps in its own Keychain entry.
    var keptAccount: GoogleAccount? = account
    private(set) var currentAccount: GoogleAccount?

    private(set) var requestedScopes: [[String]] = []
    private(set) var hints: [String?] = []
    private(set) var accessTokenRequests = 0
    private(set) var signOutCount = 0
    private(set) var handledURLs: [URL] = []

    init() {}

    func restorePreviousSignIn() async throws(GoogleSignInClientError) -> Bool {
        let restored = try restoreResult.get()
        if restored { currentAccount = keptAccount }
        return restored
    }

    func signIn(scopes: [String], hint: String?) async throws(GoogleSignInClientError) -> GoogleSignInResult {
        requestedScopes.append(scopes)
        hints.append(hint)
        let result = try signInResult.get()
        keptAccount = result.account
        currentAccount = result.account
        return result
    }

    func freshAccessToken() async throws(GoogleSignInClientError) -> String {
        accessTokenRequests += 1
        let token = try accessTokenResult.get()
        if currentAccount == nil { currentAccount = keptAccount }
        return token
    }

    func signOut() {
        signOutCount += 1
        keptAccount = nil
        currentAccount = nil
    }

    /// Forgets what a fresh launch of the app wouldn't have in memory: the SDK's current user.
    func simulateRelaunch() {
        currentAccount = nil
    }

    func handle(_ url: URL) -> Bool {
        handledURLs.append(url)
        return false
    }
}
#endif
