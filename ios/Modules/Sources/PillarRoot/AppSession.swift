import Observation
import PillarAuth
import PillarSync

/// The app's sign-in. In Debug builds UI tests can swap it for a fresh one on other fakes (`UITestScenarios`),
/// which stands in for a relaunch; a release build never replaces it.
@MainActor
@Observable
public final class AppSession {
    public private(set) var auth: AuthModel
    /// Bumped each time `auth` is replaced, so the views under it start afresh: no sheet left open, no state kept.
    public private(set) var generation = 0

    #if DEBUG
    /// Public for the apps' tests (decision 0177). An app gets its session from `AppRoot`.
    public init(auth: AuthModel) {
        self.auth = auth
    }
    #else
    init(auth: AuthModel) {
        self.auth = auth
    }
    #endif

    #if DEBUG
    /// The newest switch, so the next one can wait for it.
    private var lastSwitch: Task<Void, Never>?

    /// Replaces the sign-in with `auth`, as a relaunch on it would. The old model is signed out first, and its
    /// sign-out hook (which clears the app's data) finishes before `auth` is put in place, whether this call started
    /// the sign-out or the user or Google already had, so a late clear can't wipe what the new scenario writes.
    /// Switches run one at a time, in the order they were asked: each waits for the one before it, so the last asked
    /// ends in place and every model replaced before it is signed out. Signing out cancels the old model's retries
    /// and timers, so nothing it scheduled outlives it.
    ///
    /// `beforeSignOut` runs just before the old model is signed out, and `beforeSwap` once its hook has finished and
    /// before `auth` is put in place, both inside this switch's turn: the app starts its mail over there.
    func replace(
        with auth: AuthModel,
        beforeSignOut: @escaping @MainActor () -> Void = {},
        beforeSwap: @escaping @MainActor () async -> Void = {}
    ) async {
        let previous = lastSwitch
        let this = Task { @MainActor in
            await previous?.value
            beforeSignOut()
            await self.auth.signOut()
            // A model already signed out returns from `signOut()` at once, with its hook maybe still running.
            await self.auth.waitForSignOutHook()
            await beforeSwap()
            self.auth = auth
            self.generation += 1
        }
        lastSwitch = this
        await this.value
    }
    #endif
}

/// The Gmail client's tokens come from whichever sign-in the session holds now, so a UI test's scenario switch
/// (`AppSession.replace`) doesn't leave the mail asking a signed-out model. It is declared here, beside the class,
/// because the protocol is `Sendable`, and Swift accepts that conformance only in the class's own file.
extension AppSession: AccessTokenProvider {
    public func accessToken() async throws -> String {
        try await auth.accessToken()
    }
}
