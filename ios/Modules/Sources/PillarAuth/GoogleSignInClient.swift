import PillarSync
import Foundation

/// The OAuth scopes the app asks for beyond what sign-in itself asks for (`openid`, `email`, `profile`).
/// Exactly `gmail.modify` and nothing wider (NFR-11); the service refuses a grant with any other.
public enum AuthScopes {
    static let gmailModify = "https://www.googleapis.com/auth/gmail.modify"
    static let requested = [gmailModify]

    /// Whether `granted`, as Google reports it, holds every scope the app asks for. Gmail's calls the sync makes
    /// (`users.getProfile`, `users.labels.list`, `users.threads.list`, `users.threads.get`, `users.messages.get`,
    /// `users.history.list`) each accept `gmail.modify`, so without it every one is refused with a 403.
    public static func coversRequested(_ granted: [String]) -> Bool {
        requested.allSatisfy(granted.contains)
    }
}

/// A Google account, as the SDK names it. Kept in the Keychain with the session record, so the app can tell
/// whether the account the SDK holds is the one it signed in with.
public struct GoogleAccount: Codable, Equatable, Sendable {
    /// Google's stable ID for the account.
    package var userID: String
    /// The account's address, used as the hint on Google's account picker. Nil if the SDK gave none.
    package var email: String?

    package init(userID: String, email: String?) {
        self.userID = userID
        self.email = email
    }
}

/// What a finished interactive sign-in hands back.
public struct GoogleSignInResult: Equatable, Sendable {
    /// The one-time code for the web client, which the mail service exchanges. Nil if Google gave none.
    package var serverAuthCode: String?
    /// The account the user picked. Nil if the SDK gave no user ID.
    package var account: GoogleAccount?
    /// The scopes Google says the account granted (`GIDGoogleUser.grantedScopes`). Google's consent page can leave a
    /// requested scope unticked, and sign-in still succeeds without it. Nil if Google didn't say.
    package var grantedScopes: [String]?

    public init(serverAuthCode: String? = nil, account: GoogleAccount? = nil, grantedScopes: [String]? = nil) {
        self.serverAuthCode = serverAuthCode
        self.account = account
        self.grantedScopes = grantedScopes
    }
}

/// How a call into Google Sign-In failed, sorted by what the app does about it (`GoogleErrorClassifier`).
public enum GoogleSignInClientError: LogSafeError, Equatable, Sendable {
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

/// The app's view of Google Sign-In. `GoogleSDKClient`, in PillarAuthLive, wraps the SDK and holds no logic of its own;
/// `FakeGoogleSignInClient` stands in for it in tests. Everything the app decides lives in `AuthModel`.
@MainActor
public protocol GoogleSignInClient: AnyObject {
    /// Restores the session the SDK kept in the Keychain. False if none is kept. Throws only when one is kept
    /// but couldn't be restored: `needsSignIn` if Google refused it, otherwise it may work later.
    func restorePreviousSignIn() async throws(GoogleSignInClientError) -> Bool
    /// Shows Google's sign-in sheet asking for `scopes` on top of sign-in's own, and a server auth code. `hint` is
    /// an address Google's account picker offers first; the user can still pick another account. A sign-in
    /// replaces the session the SDK keeps with the account picked.
    func signIn(scopes: [String], hint: String?) async throws(GoogleSignInClientError) -> GoogleSignInResult
    /// The account whose session the SDK holds now. Nil before a restore, or after one that couldn't reach Google.
    var currentAccount: GoogleAccount? { get }
    /// The scopes Google says the session's account granted, as of its last token answer. Nil with no current user,
    /// or when Google didn't say.
    var grantedScopes: [String]? { get }
    /// Shows Google's consent sheet asking the current user for `scopes` again (GoogleSignIn's add-scopes flow).
    /// Answers with the scopes granted after it; a request for scopes already granted answers at once, without a
    /// sheet. `needsSignIn` with no current user.
    func addScopes(_ scopes: [String]) async throws(GoogleSignInClientError) -> GoogleSignInResult
    /// A current access token, refreshed first if it is about to expire. Restores the kept session first if an
    /// earlier restore couldn't.
    func freshAccessToken() async throws(GoogleSignInClientError) -> String
    /// Forgets the local session. The grant the service holds stays.
    func signOut()
    /// Passes on the redirect back from Google's sign-in page. True if it was one.
    func handle(_ url: URL) -> Bool
}
