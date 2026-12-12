import Foundation
import GoogleSignIn
import UIKit

/// Google Sign-In through Google's SDK. Kept as thin as it can be: each method calls the SDK once and turns the
/// answer into the app's types, so `AuthModel` holds every decision and the fake exercises it. No test signs in
/// to Google, so the calls into the SDK here are checked on a device (see the pull request that added them).
///
/// The SDK keeps the session (its refresh token) in the iOS Keychain itself, through GTMAppAuth (NFR-10).
@MainActor
final class GoogleSDKClient: GoogleSignInClient {
    private let signIn = GIDSignIn.sharedInstance

    init(config: GoogleConfig) {
        // With a server client ID, every interactive sign-in returns a server auth code for that client.
        signIn.configuration = GIDConfiguration(clientID: config.clientID, serverClientID: config.serverClientID)
    }

    func restorePreviousSignIn() async throws(GoogleSignInClientError) -> Bool {
        guard signIn.hasPreviousSignIn() else { return false }
        let result: Result<Bool, GoogleSignInClientError> = await withCheckedContinuation { continuation in
            signIn.restorePreviousSignIn { user, error in
                continuation.resume(returning: error.map { .failure(GoogleErrorClassifier.classify($0)) }
                    ?? .success(user != nil))
            }
        }
        return try result.get()
    }

    func signIn(scopes: [String]) async throws(GoogleSignInClientError) -> GoogleSignInResult {
        guard let presenter = Self.topViewController() else { throw .failed(domain: "Pillar", code: 1) }
        let result: Result<GoogleSignInResult, GoogleSignInClientError> = await withCheckedContinuation {
            continuation in
            signIn.signIn(withPresenting: presenter, hint: nil, additionalScopes: scopes) { result, error in
                if let error {
                    continuation.resume(returning: .failure(GoogleErrorClassifier.classify(error)))
                } else {
                    continuation.resume(returning: .success(GoogleSignInResult(serverAuthCode: result?.serverAuthCode)))
                }
            }
        }
        return try result.get()
    }

    func freshAccessToken() async throws(GoogleSignInClientError) -> String {
        guard let user = signIn.currentUser else { throw .needsSignIn }
        let result: Result<String, GoogleSignInClientError> = await withCheckedContinuation { continuation in
            user.refreshTokensIfNeeded { user, error in
                if let error {
                    continuation.resume(returning: .failure(GoogleErrorClassifier.classify(error)))
                } else if let token = user?.accessToken.tokenString {
                    continuation.resume(returning: .success(token))
                } else {
                    continuation.resume(returning: .failure(.needsSignIn))
                }
            }
        }
        return try result.get()
    }

    func signOut() {
        signIn.signOut()
    }

    func handle(_ url: URL) -> Bool {
        signIn.handle(url)
    }

    /// The view controller Google's sheet is presented from: the key window's topmost one.
    private static func topViewController() -> UIViewController? {
        let window = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)
        var top = window?.rootViewController
        while let presented = top?.presentedViewController { top = presented }
        return top
    }
}

/// Sorts the SDK's errors into what the app does about them. Pure, so unit tests pin it.
enum GoogleErrorClassifier {
    /// Google Sign-In's own error domain.
    static let signInDomain = kGIDSignInErrorDomain
    static let cancelledCode = GIDSignInError.canceled.rawValue
    static let noAuthInKeychainCode = GIDSignInError.hasNoAuthInKeychain.rawValue
    /// AppAuth's domain for an OAuth error answer from Google's token endpoint (`OIDOAuthTokenErrorDomain`), and
    /// its code for `invalid_grant` (`OIDErrorCodeOAuthInvalidGrant`): the refresh token was revoked or expired.
    static let oauthTokenDomain = "org.openid.appauth.oauth_token"
    static let invalidGrantCode = -10

    static func classify(_ error: any Error) -> GoogleSignInClientError {
        let error = error as NSError
        switch (error.domain, error.code) {
        case (signInDomain, cancelledCode):
            return .cancelled
        case (signInDomain, noAuthInKeychainCode), (oauthTokenDomain, invalidGrantCode):
            return .needsSignIn
        default:
            return .failed(domain: error.domain, code: error.code)
        }
    }
}
