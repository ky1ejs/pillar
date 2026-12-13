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
    /// Replaces the sign-in with `auth`, as a relaunch on it would. The old model is signed out, which cancels its
    /// retries and timers, so nothing it scheduled outlives it.
    func replace(with auth: AuthModel) {
        let old = self.auth
        self.auth = auth
        generation += 1
        Task { await old.signOut() }
    }
    #endif
}
