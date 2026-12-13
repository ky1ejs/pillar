import Observation

/// The app's sign-in. In Debug builds UI tests can swap it for a fresh one on other fakes (`UITestScenarios`),
/// which stands in for a relaunch; a release build never replaces it.
@MainActor
@Observable
final class AppSession {
    private(set) var auth: AuthModel
    /// Bumped each time `auth` is replaced, so the views under it start afresh: no sheet left open, no state kept.
    private(set) var generation = 0

    init(auth: AuthModel) {
        self.auth = auth
    }

    #if DEBUG
    /// Replaces the sign-in with `auth`, as a relaunch on it would. The old model is signed out first, and its
    /// sign-out hook (which clears the app's data) finishes before `auth` is put in place, so a late clear can't
    /// wipe what the new scenario writes. Signing out cancels the old model's retries and timers, so nothing it
    /// scheduled outlives it. A model already signed out clears nothing: a switch that needs more reset, of
    /// anything kept outside `AuthModel`, does it here once there is such a thing.
    func replace(with auth: AuthModel) async {
        await self.auth.signOut()
        self.auth = auth
        generation += 1
    }
    #endif
}
