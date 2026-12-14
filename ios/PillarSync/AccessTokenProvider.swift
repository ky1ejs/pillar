/// Supplies the OAuth access token the Gmail client sends. Sign-in provides the real one; tests use a fixed token.
public protocol AccessTokenProvider: Sendable {
    /// A current access token. Throws `AccessTokenError.needsSignIn` when there is no account or its grant is
    /// gone, and `AccessTokenError.refreshUnavailable` when a refresh failed for a reason that may pass, such as no
    /// network. Other errors pass through the client unchanged.
    func accessToken() async throws -> String
}

public enum AccessTokenError: Error, Sendable, Equatable {
    /// The user has to sign in again. Retrying won't help.
    case needsSignIn
    /// The token couldn't be refreshed right now. Retry later.
    case refreshUnavailable
    /// Google says the account didn't grant the scope the Gmail calls need, so any call could only be refused.
    /// Retrying won't help until the user grants it.
    case missingGmailAccess
}
