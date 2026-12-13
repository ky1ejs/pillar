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
    /// Replaces the sign-in with `auth`, as a relaunch on it would. The old model is signed out first, and when
    /// that call starts the sign-out, its hook (which clears the app's data) finishes before `auth` is put in
    /// place, so a late clear can't wipe what the new scenario writes. Two things this doesn't cover: a model
    /// already signed out may still be running a hook someone else started, which `replace` doesn't wait for; and
    /// nothing serialises switches, so callers must wait for one to finish before asking for the next (the UI
    /// tests do, by waiting for the label). Signing out cancels the old model's retries and timers, so nothing
    /// it scheduled outlives it.
    func replace(with auth: AuthModel) async {
        await self.auth.signOut()
        self.auth = auth
        generation += 1
    }
    #endif
}
