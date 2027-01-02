import PillarAuth
import Testing
@testable import PillarRoot

struct RootScreenTests {
    @Test(arguments: [
        (AuthState.starting, false, RootScreen.starting),
        (.starting, true, .main),
        (.signedIn, false, .main),
        (.signedInCantRefresh, false, .main),
        // Mail left in the store never shows to someone who isn't signed in.
        (.signedOut(nil), true, .signIn),
        (.signingIn, true, .signIn),
        (.notConfigured(.missing(setting: "A")), true, .signIn),
    ])
    func theScreenFollowsTheSignInAndTheKeptMail(state: AuthState, hasCachedMail: Bool, screen: RootScreen) {
        #expect(RootScreen(for: state, hasCachedMail: hasCachedMail) == screen)
    }
}
