import Foundation
import PillarAuth
import Testing
@testable import PillarAuthLive

struct GoogleErrorClassifierTests {
    @Test func sdkConstantsAreTheOnesTheClassifierAssumes() {
        #expect(GoogleErrorClassifier.signInDomain == "com.google.GIDSignIn")
        #expect(GoogleErrorClassifier.cancelledCode == -5)
        #expect(GoogleErrorClassifier.noAuthInKeychainCode == -4)
    }

    /// GoogleSignIn answers an add-scopes call for scopes already granted with this error, which the SDK client
    /// reads as the session standing as it is (`GoogleSDKClient.addScopes`).
    @Test func theSDKsAlreadyGrantedCodeIsTheOneTheClientReads() {
        #expect(GoogleErrorClassifier.scopesAlreadyGrantedCode == -8)
    }

    @Test func cancelIsCancelled() {
        let error = NSError(domain: GoogleErrorClassifier.signInDomain, code: GoogleErrorClassifier.cancelledCode)
        #expect(GoogleErrorClassifier.classify(error) == .cancelled)
    }

    @Test func noKeptSessionNeedsSignIn() {
        let error = NSError(domain: GoogleErrorClassifier.signInDomain, code: GoogleErrorClassifier.noAuthInKeychainCode)
        #expect(GoogleErrorClassifier.classify(error) == .needsSignIn)
    }

    @Test func invalidGrantNeedsSignIn() {
        // AppAuth's error for Google answering invalid_grant to a refresh: access removed, or the token expired.
        let error = NSError(domain: "org.openid.appauth.oauth_token", code: -10)
        #expect(GoogleErrorClassifier.classify(error) == .needsSignIn)
    }

    @Test func networkErrorKeepsTheSession() {
        let error = NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)
        #expect(GoogleErrorClassifier.classify(error) == .unavailable(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet))
    }
}

struct GoogleErrorClassesTests {
    typealias C = GoogleErrorClassifier

    @Test func sdkCodesAreTheOnesTheClassifierAssumes() {
        #expect(C.refreshTokenExpiredCode == -11)
        #expect(C.keychainCode == -2)
    }

    @Test(arguments: [
        // The grant is gone: sign in again.
        (C.signInDomain, -4, GoogleSignInClientError.needsSignIn),
        (C.signInDomain, -11, .needsSignIn),
        ("org.openid.appauth.oauth_token", -10, .needsSignIn),
        // Google can't be reached right now: the session stands.
        (NSURLErrorDomain, NSURLErrorTimedOut, .unavailable(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)),
        ("org.openid.appauth.general", -5, .unavailable(domain: "org.openid.appauth.general", code: -5)),
        ("org.openid.appauth.general", -6, .unavailable(domain: "org.openid.appauth.general", code: -6)),
        ("org.openid.appauth.remote-http", 503, .unavailable(domain: "org.openid.appauth.remote-http", code: 503)),
        (C.signInDomain, -2, .unavailable(domain: C.signInDomain, code: -2)),
        // Anything else.
        (C.signInDomain, -1, .failed(domain: C.signInDomain, code: -1)),
        ("org.openid.appauth.oauth_token", -9, .failed(domain: "org.openid.appauth.oauth_token", code: -9)),
    ])
    func classes(domain: String, code: Int, expected: GoogleSignInClientError) {
        #expect(C.classify(NSError(domain: domain, code: code)) == expected)
    }
}
