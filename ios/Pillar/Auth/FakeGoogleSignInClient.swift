#if DEBUG
import Foundation

/// Google Sign-In that answers from a script, for unit tests and for UI tests (selected by a launch argument,
/// see `AppEnvironment`). It never reaches Google. Debug builds only.
///
/// Like the SDK, it keeps one session: a sign-in replaces it with the account picked, and `currentAccount` is
/// set by a restore, by a sign-in, and by a token refresh after a restore that couldn't reach Google.
///
/// Like the SDK, it has one slot for the answer it owes: GoogleSignIn 10.1.0's `GIDSignIn` keeps one
/// `_currentOptions`, which every sign-in and restore sets, and a flow that finishes answers whichever call set
/// it last. So a call into the SDK while a sign-in's sheet is up, or a sign-in or restore while a restore is out,
/// would leave the earlier call unanswered. The fake answers both, and counts such calls in `overlappingCalls`
/// so tests can show the app makes none.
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
    /// Calls that, on the SDK, would have taken the answer of a sign-in or restore still out.
    private(set) var overlappingCalls = 0
    private var signInsOut = 0
    private var restoresOut = 0

    /// Notes a call into the SDK. `restores`: the call sets the SDK's pending answer (a sign-in, or a restore).
    private func noteCall(restores: Bool) {
        if signInsOut > 0 || (restores && restoresOut > 0) { overlappingCalls += 1 }
    }
    private(set) var hints: [String?] = []
    private var holdsNextSignIn = false
    private var holdsNextAccessToken = false
    private var heldSignIn: CheckedContinuation<Void, Never>?
    private var holdsNextRestore = false
    private var heldRestore: CheckedContinuation<Void, Never>?

    /// Makes the next restore wait until `releaseRestore()`. It answers with `restoreResult` as it is then.
    func holdNextRestore() { holdsNextRestore = true }
    var isHoldingARestore: Bool { heldRestore != nil }
    func releaseRestore() {
        heldRestore?.resume()
        heldRestore = nil
    }
    private var heldAccessToken: CheckedContinuation<Void, Never>?

    /// Makes the next sign-in wait, with Google's sheet up, until `releaseSignIn()`. It answers with
    /// `signInResult` as it is then.
    func holdNextSignIn() { holdsNextSignIn = true }
    var isHoldingASignIn: Bool { heldSignIn != nil }
    func releaseSignIn() {
        heldSignIn?.resume()
        heldSignIn = nil
    }

    /// Makes the next token refresh wait until `releaseAccessToken()`. It answers with `accessTokenResult` as it
    /// is then.
    func holdNextAccessToken() { holdsNextAccessToken = true }
    var isHoldingAnAccessToken: Bool { heldAccessToken != nil }
    func releaseAccessToken() {
        heldAccessToken?.resume()
        heldAccessToken = nil
    }
    private(set) var accessTokenRequests = 0
    private(set) var signOutCount = 0
    private(set) var handledURLs: [URL] = []

    init() {}

    func restorePreviousSignIn() async throws(GoogleSignInClientError) -> Bool {
        noteCall(restores: true)
        restoresOut += 1
        defer { restoresOut -= 1 }
        if holdsNextRestore {
            holdsNextRestore = false
            await withCheckedContinuation { heldRestore = $0 }
        }
        let restored = try restoreResult.get()
        if restored { currentAccount = keptAccount }
        return restored
    }

    func signIn(scopes: [String], hint: String?) async throws(GoogleSignInClientError) -> GoogleSignInResult {
        noteCall(restores: true)
        signInsOut += 1
        defer { signInsOut -= 1 }
        requestedScopes.append(scopes)
        hints.append(hint)
        if holdsNextSignIn {
            holdsNextSignIn = false
            await withCheckedContinuation { heldSignIn = $0 }
        }
        let result = try signInResult.get()
        keptAccount = result.account
        currentAccount = result.account
        return result
    }

    func freshAccessToken() async throws(GoogleSignInClientError) -> String {
        accessTokenRequests += 1
        // With no current user the SDK client restores the session first (`GoogleSDKClient.freshAccessToken`).
        let restores = currentAccount == nil
        noteCall(restores: restores)
        if restores { restoresOut += 1 }
        defer { if restores { restoresOut -= 1 } }
        if holdsNextAccessToken {
            holdsNextAccessToken = false
            await withCheckedContinuation { heldAccessToken = $0 }
        }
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
