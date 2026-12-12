import Foundation
import Testing
@testable import Pillar

struct GoogleErrorClassifierTests {
    @Test func sdkConstantsAreTheOnesTheClassifierAssumes() {
        #expect(GoogleErrorClassifier.signInDomain == "com.google.GIDSignIn")
        #expect(GoogleErrorClassifier.cancelledCode == -5)
        #expect(GoogleErrorClassifier.noAuthInKeychainCode == -4)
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
        #expect(GoogleErrorClassifier.classify(error) == .failed(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet))
    }
}
