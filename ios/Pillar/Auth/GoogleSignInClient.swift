import Foundation

/// The OAuth scopes the app asks for beyond what sign-in itself asks for (`openid`, `email`, `profile`).
/// Exactly `gmail.modify` and nothing wider (NFR-11); the service refuses a grant with any other.
enum AuthScopes {
    static let requested = ["https://www.googleapis.com/auth/gmail.modify"]
}

/// What a finished interactive sign-in hands back.
struct GoogleSignInResult: Equatable, Sendable {
    /// The one-time code for the web client, which the mail service exchanges. Nil if Google gave none.
    var serverAuthCode: String?
}

/// How a call into Google Sign-In failed, sorted by what the app does about it.
enum GoogleSignInClientError: Error, Equatable, Sendable {
    /// The user closed the sign-in sheet.
    case cancelled
    /// No session to restore, or Google refused the stored one (revoked, expired): sign in again.
    case needsSignIn
    /// Anything else, such as no network. Says nothing about the stored session.
    case failed(domain: String, code: Int)
}

/// The app's view of Google Sign-In. `GoogleSDKClient` wraps the SDK and holds no logic of its own;
/// `FakeGoogleSignInClient` stands in for it in tests. Everything the app decides lives in `AuthModel`.
@MainActor
protocol GoogleSignInClient: AnyObject {
    /// Restores the session the SDK kept in the Keychain. False if there is none.
    func restorePreviousSignIn() async throws(GoogleSignInClientError) -> Bool
    /// Shows Google's sign-in sheet asking for `scopes` on top of sign-in's own, and a server auth code.
    func signIn(scopes: [String]) async throws(GoogleSignInClientError) -> GoogleSignInResult
    /// A current access token, refreshed first if it is about to expire.
    func freshAccessToken() async throws(GoogleSignInClientError) -> String
    /// Forgets the local session. The grant the service holds stays.
    func signOut()
    /// Passes on the redirect back from Google's sign-in page. True if it was one.
    func handle(_ url: URL) -> Bool
}
