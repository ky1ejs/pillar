import Foundation
internal import GoogleSignIn
import PillarAuth

#if canImport(UIKit)
import UIKit

/// What Google's sheet is presented from.
typealias SignInPresenter = UIViewController
#else
import AppKit

/// What Google's sheet is presented from.
typealias SignInPresenter = NSWindow
#endif

// The function is written out for each system, and the aliases stay internal. A public alias here has one symbol ID for two
// declarations, one for each system, and in some scans `scripts/dead-code ios` then reports one as needlessly public.

#if canImport(UIKit)
/// Google Sign-In through Google's SDK. Building it sets up the SDK's shared instance, which reads and writes the
/// Keychain and UserDefaults, so no test does.
/// - Parameter presenter: what to present Google's sheet from, asked each time one is about to show. Nil when there is
///   nothing to present from: the call then fails.
@MainActor
public func googleSignInClient(
    config: GoogleConfig, presenter: @escaping @MainActor () -> UIViewController?
) -> any GoogleSignInClient {
    GoogleSDKClient(config: config, presenter: presenter)
}
#else
/// Google Sign-In through Google's SDK, as on the iPhone, with the sheet presented from a window.
@MainActor
public func googleSignInClient(
    config: GoogleConfig, presenter: @escaping @MainActor () -> NSWindow?
) -> any GoogleSignInClient {
    GoogleSDKClient(config: config, presenter: presenter)
}
#endif

/// Google Sign-In through Google's SDK. Kept as thin as it can be: each method calls the SDK once and turns the
/// answer into the app's types, so `AuthModel` holds every decision and the fake exercises it. No test signs in
/// to Google, so the calls into the SDK here are checked on a device (see the pull request that added them).
///
/// The SDK keeps the session (its refresh token) in the iOS Keychain itself, through GTMAppAuth (NFR-10).
@MainActor
final class GoogleSDKClient: GoogleSignInClient {
    private let signIn = GIDSignIn.sharedInstance
    private let presenter: @MainActor () -> SignInPresenter?

    init(config: GoogleConfig, presenter: @escaping @MainActor () -> SignInPresenter?) {
        self.presenter = presenter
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

    var currentAccount: GoogleAccount? {
        signIn.currentUser.flatMap(Self.account(of:))
    }

    func signIn(scopes: [String], hint: String?) async throws(GoogleSignInClientError) -> GoogleSignInResult {
        guard let presenter = presenter() else { throw .failed(domain: "Pillar", code: 1) }
        let result: Result<GoogleSignInResult, GoogleSignInClientError> = await withCheckedContinuation {
            continuation in
            signIn.signIn(withPresenting: presenter, hint: hint, additionalScopes: scopes) { result, error in
                if let error {
                    continuation.resume(returning: .failure(GoogleErrorClassifier.classify(error)))
                } else {
                    continuation.resume(returning: .success(GoogleSignInResult(
                        serverAuthCode: result?.serverAuthCode,
                        account: result.flatMap { Self.account(of: $0.user) },
                        grantedScopes: result?.user.grantedScopes
                    )))
                }
            }
        }
        return try result.get()
    }

    var grantedScopes: [String]? {
        signIn.currentUser?.grantedScopes
    }

    func addScopes(_ scopes: [String]) async throws(GoogleSignInClientError) -> GoogleSignInResult {
        guard let user = signIn.currentUser else { throw .needsSignIn }
        guard let presenter = presenter() else { throw .failed(domain: "Pillar", code: 1) }
        let answer: Result<GoogleSignInResult?, GoogleSignInClientError> = await withCheckedContinuation {
            continuation in
            user.addScopes(scopes, presenting: presenter) { result, error in
                let error = error as NSError?
                if let error, error.domain != GoogleErrorClassifier.signInDomain
                    || error.code != GoogleErrorClassifier.scopesAlreadyGrantedCode {
                    continuation.resume(returning: .failure(GoogleErrorClassifier.classify(error)))
                } else {
                    continuation.resume(returning: .success(result.map { result in
                        GoogleSignInResult(
                            serverAuthCode: result.serverAuthCode,
                            account: Self.account(of: result.user),
                            grantedScopes: result.user.grantedScopes
                        )
                    }))
                }
            }
        }
        if let result = try answer.get() { return result }
        // Every scope was granted already, which the SDK answers as an error: the session stands as it is.
        return GoogleSignInResult(serverAuthCode: nil, account: currentAccount, grantedScopes: grantedScopes)
    }

    func freshAccessToken() async throws(GoogleSignInClientError) -> String {
        // After a launch whose restore couldn't reach Google, the SDK has no current user yet: restore it now.
        if signIn.currentUser == nil {
            guard try await restorePreviousSignIn() else { throw .needsSignIn }
        }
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

    private nonisolated static func account(of user: GIDGoogleUser) -> GoogleAccount? {
        user.userID.map { GoogleAccount(userID: $0, email: user.profile?.email) }
    }
}

/// Sorts the SDK's errors into what the app does about them. Pure, so unit tests pin it. The codes come from
/// GoogleSignIn 10.1.0's `GIDSignIn.h` and AppAuth 3's `OIDError.h`; which ones a real device produces for
/// each case is unverified until a sign-in on a device.
enum GoogleErrorClassifier {
    /// Google Sign-In's own error domain, `kGIDSignInErrorDomain`.
    static let signInDomain = kGIDSignInErrorDomain
    static let cancelledCode = GIDSignInError.canceled.rawValue // -5
    static let noAuthInKeychainCode = GIDSignInError.hasNoAuthInKeychain.rawValue // -4
    static let refreshTokenExpiredCode = GIDSignInError.refreshTokenExpired.rawValue // -11
    static let keychainCode = GIDSignInError.keychain.rawValue // -2
    static let scopesAlreadyGrantedCode = GIDSignInError.scopesAlreadyGranted.rawValue // -8
    /// AppAuth's domain for an OAuth error answer from Google's token endpoint (`OIDOAuthTokenErrorDomain`), and
    /// its code for `invalid_grant` (`OIDErrorCodeOAuthInvalidGrant`): the refresh token was revoked or expired.
    static let oauthTokenDomain = "org.openid.appauth.oauth_token"
    static let invalidGrantCode = -10
    /// AppAuth's general domain (`OIDGeneralErrorDomain`), with its network (-5) and server (-6) error codes.
    static let appAuthGeneralDomain = "org.openid.appauth.general"
    static let appAuthNetworkCode = -5
    static let appAuthServerCode = -6
    /// AppAuth's domain for a non-OAuth HTTP error answer (`OIDHTTPErrorDomain`), coded by HTTP status.
    static let appAuthHTTPDomain = "org.openid.appauth.remote-http"

    static func classify(_ error: any Error) -> GoogleSignInClientError {
        let error = error as NSError
        switch (error.domain, error.code) {
        case (signInDomain, cancelledCode):
            return .cancelled
        case (signInDomain, noAuthInKeychainCode), (signInDomain, refreshTokenExpiredCode),
             (oauthTokenDomain, invalidGrantCode):
            return .needsSignIn
        case (NSURLErrorDomain, _), (appAuthHTTPDomain, _), (appAuthGeneralDomain, appAuthNetworkCode),
             (appAuthGeneralDomain, appAuthServerCode), (signInDomain, keychainCode):
            return .unavailable(domain: error.domain, code: error.code)
        default:
            return .failed(domain: error.domain, code: error.code)
        }
    }
}
