import Foundation

/// The OAuth scopes the app asks for beyond what sign-in itself asks for (`openid`, `email`, `profile`).
/// Exactly `gmail.modify` and nothing wider (NFR-11); the service refuses a grant with any other.
enum AuthScopes {
    static let requested = ["https://www.googleapis.com/auth/gmail.modify"]
}

/// A Google account, as the SDK names it. Kept in the Keychain with the session record, so the app can tell
/// whether the account the SDK holds is the one it signed in with.
struct GoogleAccount: Codable, Equatable, Sendable {
    /// Google's stable ID for the account.
    var userID: String
    /// The account's address, used as the hint on Google's account picker. Nil if the SDK gave none.
    var email: String?
}

/// What a finished interactive sign-in hands back.
struct GoogleSignInResult: Equatable, Sendable {
    /// The one-time code for the web client, which the mail service exchanges. Nil if Google gave none.
    var serverAuthCode: String?
    /// The account the user picked. Nil if the SDK gave no user ID.
    var account: GoogleAccount?
}

/// How a call into Google Sign-In failed, sorted by what the app does about it (`GoogleErrorClassifier`).
enum GoogleSignInClientError: Error, Equatable, Sendable {
    /// The user closed the sign-in sheet.
    case cancelled
    /// No session is kept, or Google says the grant is gone (revoked or expired): sign in again.
    case needsSignIn
    /// Google couldn't be reached or answered with a passing error (no network, a 5xx, a locked Keychain).
    /// The kept session stands; try again later.
    case unavailable(domain: String, code: Int)
    /// Anything else. Says nothing about whether the grant is gone, so a kept session stands.
    case failed(domain: String, code: Int)
}

/// The app's view of Google Sign-In. `GoogleSDKClient` wraps the SDK and holds no logic of its own;
/// `FakeGoogleSignInClient` stands in for it in tests. Everything the app decides lives in `AuthModel`.
@MainActor
protocol GoogleSignInClient: AnyObject {
    /// Restores the session the SDK kept in the Keychain. False if none is kept. Throws only when one is kept
    /// but couldn't be restored: `needsSignIn` if Google refused it, otherwise it may work later.
    func restorePreviousSignIn() async throws(GoogleSignInClientError) -> Bool
    /// Shows Google's sign-in sheet asking for `scopes` on top of sign-in's own, and a server auth code. `hint` is
    /// an address Google's account picker offers first; the user can still pick another account. A sign-in
    /// replaces the session the SDK keeps with the account picked.
    func signIn(scopes: [String], hint: String?) async throws(GoogleSignInClientError) -> GoogleSignInResult
    /// The account whose session the SDK holds now. Nil before a restore, or after one that couldn't reach Google.
    var currentAccount: GoogleAccount? { get }
    /// A current access token, refreshed first if it is about to expire. Restores the kept session first if an
    /// earlier restore couldn't.
    func freshAccessToken() async throws(GoogleSignInClientError) -> String
    /// Forgets the local session. The grant the service holds stays.
    func signOut()
    /// Passes on the redirect back from Google's sign-in page. True if it was one.
    func handle(_ url: URL) -> Bool
}
