import Foundation
import Observation
import PillarService
import PillarSync
import os

/// Where sign-in stands.
public enum AuthState: Equatable, Sendable {
    /// Restoring the last session at launch, or waiting to: a launch before the first unlock, when neither the SDK
    /// nor the app can read what it kept, waits here for `resume()`.
    case starting
    /// The build has no usable Google client IDs or service URL, so sign-in can't start.
    case notConfigured(ConfigProblem)
    /// No session: none was kept, or Google says the grant is gone.
    case signedOut(SignInNotice?)
    case signingIn
    /// Signed in, with a session Google last refreshed fine.
    case signedIn
    /// Signed in, but Google couldn't be reached to restore or refresh the session (offline, say), or the app's
    /// Keychain entries couldn't be read yet (`AuthModel.isWaitingForKeychain`). The app works from what it keeps;
    /// `resume()` tries again on foreground and when the network returns.
    case signedInCantRefresh
}

/// What the sign-in screen says above its button.
public enum SignInNotice: Equatable, Sendable {
    /// The last sign-in failed; the message says why.
    case failed(String)
    /// Google refused the kept session: revoked or expired.
    case sessionEnded
}

/// Where handing the server auth code to the mail service stands, as Settings shows it.
public enum HandOffState: Equatable, Sendable {
    /// Signed out: nothing to hand off. Also a session whose record couldn't be read yet
    /// (`AuthModel.isWaitingForKeychain`); a session otherwise has one of the other states.
    case idle
    /// Owed, with a post in flight.
    case sending
    /// The service holds the sign-in.
    case delivered
    /// The service couldn't be reached. The code is in the Keychain and is posted again, with backoff and on
    /// foreground, until the service takes it or its deadline (`AuthModel.owedCodeMaxAge`) passes.
    case owed
    /// The service doesn't hold this sign-in, or the app can't tell that it does: it refused the code, the code
    /// expired or was lost before it could be delivered, or Link picked another account. Mail still works
    /// (FR-38); `linkService()` gets a fresh code. The message says why. Kept across launches.
    case notLinked(String)
}

/// Called on sign-out after the session is forgotten, to clear what the app keeps for the account. The app's
/// local store wires its clear here. The session record is deleted only after it succeeds. If it fails or
/// the app stops during it, the next launch or sign-in finds the record and runs it again: it must be safe to run
/// more than once. Two runs never overlap.
public typealias SignOutHook = @MainActor () async throws -> Void

/// What sign-in runs on: the clients when the build is configured, or why it isn't.
public enum AuthSetup {
    case configured(google: any GoogleSignInClient, service: any MailServiceClient)
    case notConfigured(ConfigProblem)
}

/// Work scheduled for a time; cancelling it stops it from running.
@MainActor
final class ScheduledWork {
    private let onCancel: () -> Void

    init(onCancel: @escaping () -> Void) {
        self.onCancel = onCancel
    }

    func cancel() {
        onCancel()
    }
}

/// The time, and work scheduled for a time, so tests can move the clock by hand.
@MainActor
struct AuthClock {
    var now: @MainActor () -> Date
    var schedule: @MainActor (Date, @escaping @MainActor @Sendable () async -> Void) -> ScheduledWork

    static let system = AuthClock(
        now: { Date() },
        schedule: { date, action in
            let task = Task { @MainActor in
                let wait = date.timeIntervalSinceNow
                if wait > 0 {
                    do { try await Task.sleep(for: .seconds(wait)) } catch { return }
                }
                guard !Task.isCancelled else { return }
                await action()
            }
            return ScheduledWork { task.cancel() }
        }
    )
}

/// A server auth code the service hasn't taken yet, as kept in the Keychain.
struct OwedCode: Codable, Equatable, Sendable {
    var code: String
    /// When Google issued it, near enough: when sign-in returned it.
    var issuedAt: Date

    /// When it can no longer be exchanged, and is dropped.
    var deadline: Date { issuedAt.addingTimeInterval(AuthModel.owedCodeMaxAge) }
}

/// What the app keeps in the Keychain beside the SDK's own session: the account the session (and the app's
/// data) is for, and where the hand-off stands. Written while signed in, deleted at sign-out, so Settings shows
/// the same hand-off state after a relaunch.
struct KeptSession: Codable, Equatable, Sendable {
    enum HandOff: Codable, Equatable, Sendable {
        /// A code is owed; its own Keychain entry (`OwedCode`) holds it.
        case pending
        case linked
        case notLinked(String)
    }

    var account: GoogleAccount?
    var handOff: HandOff
    /// Present while the session may still have local data to erase.
    var cleanupPending: Bool? = nil
}

/// Sign-in, the hand-off of the server auth code to the mail service, sign-out and the access token.
///
/// ## The hand-off
///
/// The server auth code is a credential that lives 10 minutes. Two Keychain entries hold the hand-off: the owed
/// code (`owedCodeKey`, an `OwedCode`), and the session record (`sessionKey`, a `KeptSession`: the account and
/// pending, linked or not linked). The record lives from sign-in to sign-out; the owed code from the moment a
/// sign-in returns it until the service answers, its deadline passes, or the session ends. The hand-off
/// (`HandOffRecord`) moves like this; "R:" is what the session record then holds:
///
/// | From       | Event                                                        | To                                       |
/// |------------|--------------------------------------------------------------|------------------------------------------|
/// | none       | sign-in returns a code, kept                                 | owed: posted, deadline set; R: pending   |
/// | none       | sign-in returns a code the Keychain can't keep               | owed for one post; R: pending            |
/// | none       | sign-in returns no code                                      | not linked; R: not linked                |
/// | owed       | post succeeds before the deadline                            | linked; code deleted; R: linked          |
/// | owed       | post refused (400, 403, 413, 415, a 502 with a reason)       | not linked; code deleted; R: not linked  |
/// | owed       | 409, then before the deadline status signed in / signed out or unreadable | linked / not linked; code deleted |
/// | owed       | no answer, 429, 503 or a bare 5xx, before the deadline       | owed; retry only if before the deadline  |
/// | owed       | any answer (post or status) after the deadline               | not linked (expired); the answer dropped |
/// | owed       | no answer, 429, 503 or a bare 5xx, with the code not kept    | not linked; code deleted                 |
/// | owed       | deadline: its timer, a late retry, foreground, network, launch | not linked (expired); code deleted     |
/// | owed       | app relaunched before the deadline                           | owed: posted again, original deadline    |
/// | linked     | foreground, network return                                   | linked (nothing posted)                  |
/// | linked     | app relaunched                                               | linked, from R                           |
/// | not linked | a post or status check in flight at the deadline answers     | not linked (expired); the answer dropped |
/// | not linked | foreground, network return                                   | not linked (nothing posted)              |
/// | not linked | app relaunched                                               | not linked, with R's reason              |
/// | not linked | Link: the session's account, with a code                     | as from none, under a new generation     |
/// | not linked | Link: another account                                        | not linked (refused); code not posted; a new generation, so an older post or status check still out is ignored |
/// | not linked | Link cancelled / failed                                      | not linked / not linked with the error; a failed Link starts a new generation |
/// | not linked | Link while a Link is out                                     | not linked; the second Link does nothing |
/// | linked / owed | the SDK holds another account than R's, seen at launch or by a refresh | not linked (another account); code deleted, a new generation |
/// | (launch)   | R pending but no code                                        | not linked (lost)                        |
/// | (launch)   | no R, R garbled, or R names no account                       | none: the session is ended (whose is it?) |
/// | (launch)   | R or the code can't be read (a Keychain error, such as before the first unlock) | nothing loaded; the session stays (`signedInCantRefresh`); read again on `resume()` |
/// | any        | sign-out, or Google says the grant is gone                   | none; code deleted and work cancelled at once; R deleted once the sign-out hook returns |
/// | none       | app relaunched with R left                                   | none; any code is deleted, the sign-out hook runs, then R is deleted |
/// | none       | app relaunched, R can't be read, protected data available    | none; any code is deleted, R is left for the next sign-in to check |
/// | none       | app relaunched, R can't be read, protected data unavailable (before the first unlock) | stays `.starting`, nothing deleted; `resume()` runs the launch restore again |
/// | none       | sign-in finds R left (or can't read it)                      | the sign-out hook runs and R is deleted before Google's sheet shows |
///
/// Each new code starts a new generation, and so does every end of an owed code that isn't its own answer (the
/// deadline, a failed Link, a Link picking another account, sign-out); timers and in-flight posts and status
/// checks of an older generation change nothing. An answer that arrives after the code's deadline is dropped
/// too, even before the deadline timer has run: after the deadline the user links again with Link. A session
/// has an epoch too, bumped when it begins or ends: an answer from Google asked for in an older session (a
/// restore, a refresh, a sign-in, a Link) is dropped. Settings
/// derives what it shows from the record and the clock (`handOff`), so an owed code past its deadline reads as
/// not linked even in the instant before the deadline timer runs.
///
/// ## Answers that arrive late
///
/// Each wait below can be overtaken by other events. What happens to its answer:
///
/// | Wait                                   | Overtaken by                                   | Its answer                                  |
/// |----------------------------------------|------------------------------------------------|---------------------------------------------|
/// | the launch restore (`start()`, or `resume()` after a launch that couldn't tell) | sign-out             | dropped (epoch); queued, it never reaches Google; out, the SDK saves the session back when it answers, and the sign-out queued behind it clears that |
/// | the launch restore                     | sign-in, Link, a second `start()`              | can't happen: refused while `.starting` or before `start()` |
/// | the launch restore                     | `resume()`                                     | applies; `resume()` does nothing while `.starting`, except run the restore again once after a launch that couldn't tell |
/// | the launch restore                     | `accessToken()`                                | applies; the token call gets `refreshUnavailable` without asking Google |
/// | the launch's sign-out hook (R left)    | sign-out                                       | R is left to sign-out's own hook; the state stays signed out |
/// | the sign-out hook (any)                | sign-in                                        | sign-in waits for it, then checks R again   |
/// | the sign-out hook (any)                | a relaunch (the app was stopped)               | R is still there, so the launch runs the hook again |
/// | sign-in's Google sheet or wait for a hook | sign-out                                    | dropped (epoch)                             |
/// | sign-in's place in the queue (behind an older session's refresh) | sign-out                  | never reaches Google: no sheet shows        |
/// | sign-in                                | a second sign-in, Link                         | can't happen: refused while `.signingIn` or while a Link is out |
/// | Link's place in the queue (behind a refresh) | sign-out                                  | never reaches Google: no sheet shows; answers `cancelled` once the call ahead answers, and sign-in works after it |
/// | Link's Google sheet                    | sign-out, or sign-out then a new sign-in       | dropped (epoch); a new sign-in is refused until Google answers Link |
/// | Link's Google sheet                    | a second Link, `resume()`, `accessToken()`     | applies; none of them calls Google until Google answers Link |
/// | Link's Google sheet                    | the old code's deadline or retry               | applies (each new code is a new generation) |
/// | Link's post of the new code            | `accessToken()`, `resume()`                    | applies; tokens flow during the post (`isLinking` is already reset) |
/// | a token refresh (`accessToken()`)      | sign-out, a revoked grant elsewhere            | dropped (epoch); the caller gets `needsSignIn`; queued, it never reaches Google, and a refresh after the sign-out doesn't share it |
/// | a token refresh                        | a second refresh (two `resume()`s, sync)       | both share one call into Google (`SerialGoogleClient`) |
/// | a token refresh                        | sign-in, Link                                  | can't be overtaken: their call into Google queues behind it |
/// | a post or status check                 | the deadline, a Link, sign-out                 | dropped (generation)                        |
///
/// Google's SDK keeps one session, and an interactive sign-in replaces it with the account picked. So when
/// Link picks another account, its code isn't posted and the record keeps the session's account, and
/// `accessToken()` gives no token while the SDK holds another account than the record's. The session's account
/// is known while signed in, except while the record couldn't be read (`isWaitingForKeychain`): a sign-in
/// without one isn't kept, and a launch without it ends the session. The SDK also keeps one pending answer
/// (GoogleSignIn 10.1.0 keeps one `_currentOptions`), so a sign-in or restore started while another is out
/// would take that call's answer. So the model wraps its Google client in `SerialGoogleClient`: every restore,
/// refresh, sign-in and Link queues behind the call before it, and concurrent refreshes share one call. A
/// sign-out drops every call still queued, so none reaches Google for a session that has ended.
@MainActor
@Observable
public final class AuthModel {
    public private(set) var state: AuthState = .starting

    /// What the hand-off record means at the current time.
    public var handOff: HandOffState {
        switch record {
        case .none: .idle
        case .linked: .delivered
        case .notLinked(let reason): .notLinked(reason)
        case .owed(let owed):
            if clock.now() >= owed.deadline { .notLinked(Self.expiredReason) } else if inFlight { .sending } else { .owed }
        }
    }

    /// The Keychain key of the server auth code the service hasn't taken yet.
    static let owedCodeKey = "owed-server-auth-code"
    /// The Keychain key of the session record (`KeptSession`).
    static let sessionKey = "session-record"
    /// How long an owed code is kept. Google's authorization codes live 10 minutes ("Token types", Google Cloud
    /// authentication docs: authorization codes, lifetime 10 minutes, single use), so after that the service
    /// could only be refused, and the code is dropped.
    nonisolated static let owedCodeMaxAge: TimeInterval = 10 * 60
    /// Waits before each retry of an owed code, counted from the failure before. A retry that would land at or
    /// after the deadline isn't scheduled; the deadline timer ends the hand-off instead.
    static let retryDelays: [TimeInterval] = [5, 15, 30, 60, 120, 240]
    public static let expiredReason = "The mail service couldn't be reached before the sign-in code expired."
    /// At launch: the record says a code was owed, but the code itself is gone (it couldn't be kept, or the app
    /// was stopped while the service was asked about a replayed code).
    static let lostReason = "The sign-in code was lost before the mail service took it."
    /// A sign-in that came back without an account ID. The session record must name the account.
    static let noAccountMessage = "Google didn't say which account signed in. Try again."

    static func differentAccountReason(picked: GoogleAccount?, expected: GoogleAccount) -> String {
        let pickedName = picked?.email.map { " (\($0))" } ?? ""
        let expectedName = expected.email ?? "the account signed in here"
        return "Link picked a different Google account\(pickedName). Link again and pick \(expectedName); "
            + "until then Pillar fetches no new mail."
    }

    private enum HandOffRecord: Equatable {
        case none
        case owed(OwedCode)
        case linked
        case notLinked(String)
    }

    /// What reading one of the app's Keychain entries found.
    private enum KeychainRead<Value> {
        case absent
        case value(Value)
        /// Something is there but doesn't decode, such as an older build's format.
        case garbled
        /// The Keychain didn't answer (before the first unlock, say). Says nothing about what is kept.
        case unreadable
    }

    private var record: HandOffRecord = .none
    private var inFlight = false
    /// Whether Link's call to Google is out: queued behind another call, or its sheet up. Set from Link's start
    /// until Google answers, before the new code's post. Meanwhile a second Link and a sign-in do nothing,
    /// Settings disables Link's button, and `accessToken()` answers `refreshUnavailable` at once rather than
    /// wait behind the sheet.
    public private(set) var isLinking = false
    /// Whether the add-scopes call (`requestGmailAccess()`) is out: queued, or Google's sheet up. Meanwhile, as
    /// for Link, a sign-in, Link and a second request do nothing, and `accessToken()` answers `refreshUnavailable`.
    private(set) var isRequestingAccess = false
    /// The scopes Google says this session's account granted, from the sign-in, the launch restore or the last
    /// token refresh. Nil until Google has said, and after sign-out.
    public private(set) var grantedScopes: [String]?
    /// Whether this session's Keychain entries (its record, its owed code) couldn't be read. Nothing is loaded
    /// and the session stays, in `signedInCantRefresh`; `resume()` reads again.
    public private(set) var isWaitingForKeychain = false
    /// The account this session is for. From the kept record, or the first account seen.
    private var account: GoogleAccount?

    public var mailAccountID: String? { isSignedIn ? account?.userID : nil }

    @ObservationIgnored private let setup: AuthSetup
    @ObservationIgnored private let secrets: any SecretStore
    @ObservationIgnored private let onSignOut: SignOutHook
    @ObservationIgnored private let clock: AuthClock
    @ObservationIgnored private var started = false
    /// The first `start()` has returned; until then a second caller waits in `startWaiters`.
    @ObservationIgnored private var startEnded = false
    @ObservationIgnored private var startWaiters: [CheckedContinuation<Void, Never>] = []
    /// Bumped by each new code and by every end of an owed code that isn't its own answer (the deadline, a failed
    /// Link, the SDK holding another account, sign-out); work of an older generation does nothing.
    @ObservationIgnored private var generation = 0
    /// Bumped when a session begins (a sign-in) or ends (sign-out, a revoked grant). An answer from Google that
    /// was asked for in an older session (a refresh, a Link) is dropped.
    @ObservationIgnored private var sessionEpoch = 0
    /// Whether the current owed code is in the Keychain, so it can wait for a retry.
    @ObservationIgnored private var owedIsKept = false
    @ObservationIgnored private var failedPosts = 0
    @ObservationIgnored private var deadlineWork: ScheduledWork?
    @ObservationIgnored private var retryWork: ScheduledWork?
    /// The sign-out hook's latest run, while it runs. Sign-in waits for it, and the next run starts after it.
    @ObservationIgnored private var hookRun: Task<Bool, Never>?
    @ObservationIgnored private var cleanupPending = false
    /// The launch found no SDK session, but couldn't read the record while protected data was unavailable, so
    /// it can't tell whether a session is kept. Stays `.starting`; `resume()` runs the launch restore again.
    @ObservationIgnored private var launchUndecided = false
    @ObservationIgnored private let isProtectedDataAvailable: @MainActor () -> Bool
    @ObservationIgnored private let log = Logger(subsystem: "dev.kylejs.pillar", category: "auth")

    /// - Parameters:
    ///   - setup: the Google client in it is wrapped in a `SerialGoogleClient`, so calls into it never overlap.
    ///   - isProtectedDataAvailable: whether the Keychain's after-first-unlock items can be read now; the app
    ///     passes `UIApplication.isProtectedDataAvailable`.
    public convenience init(
        setup: AuthSetup,
        secrets: any SecretStore,
        isProtectedDataAvailable: @escaping @MainActor () -> Bool = { true },
        onSignOut: @escaping SignOutHook
    ) {
        self.init(
            setup: setup, secrets: secrets, clock: .system, isProtectedDataAvailable: isProtectedDataAvailable,
            onSignOut: onSignOut)
    }

    /// As above, on a clock tests move by hand.
    init(
        setup: AuthSetup,
        secrets: any SecretStore,
        clock: AuthClock,
        isProtectedDataAvailable: @escaping @MainActor () -> Bool = { true },
        onSignOut: @escaping SignOutHook
    ) {
        if case .configured(let google, let service) = setup, !(google is SerialGoogleClient) {
            self.setup = .configured(google: SerialGoogleClient(google), service: service)
        } else {
            self.setup = setup
        }
        self.isProtectedDataAvailable = isProtectedDataAvailable
        self.secrets = secrets
        self.clock = clock
        self.onSignOut = onSignOut
    }

    /// Whether there is a session, refreshable right now or not. The main view shows while this holds.
    public var isSignedIn: Bool {
        state == .signedIn || state == .signedInCantRefresh
    }

    /// A cached inbox can appear during a routine restore. A pending wipe keeps it behind the splash.
    public var canShowCachedMailAtLaunch: Bool {
        guard !cleanupPending else { return false }
        if case .value(let kept) = read(KeptSession.self, at: Self.sessionKey) {
            return kept.cleanupPending != true
        }
        return true
    }

    /// Whether Google says the account didn't grant every scope the app asks for (`AuthScopes.requested`). Google's
    /// consent page can leave a scope unticked and sign-in still succeeds; then every Gmail call would be refused,
    /// so no token goes out (`AccessTokenError.missingGmailAccess`) until `requestGmailAccess()` gets it.
    /// False while Google hasn't said.
    var lacksGmailAccess: Bool {
        grantedScopes.map { !AuthScopes.coversRequested($0) } ?? false
    }

    /// Whether Google says the account granted every scope the app asks for. Then the add-scopes flow shows no
    /// sheet (GoogleSignIn answers "already granted"), so it can't help when Gmail still refuses for a missing scope.
    public var googleListsGmailAccess: Bool {
        grantedScopes.map(AuthScopes.coversRequested) ?? false
    }

    /// Whether one of Google's sheets (Link, or the add-scopes sheet) is out, so a call into Google would only
    /// queue behind it.
    private var googleSheetIsOut: Bool { isLinking || isRequestingAccess }

    #if DEBUG
    /// Whether a retry of the owed code is scheduled. For tests.
    var hasScheduledRetry: Bool { retryWork != nil }
    #endif

    /// Restores the last session, then deals with a code still owed to the service. Runs once per launch; a
    /// later caller (a silent push that launched the app) waits for that run to end rather than reading `.starting`.
    public func start() async {
        guard !started else {
            if !startEnded { await withCheckedContinuation { startWaiters.append($0) } }
            return
        }
        started = true
        defer {
            startEnded = true
            let waiters = startWaiters
            startWaiters = []
            waiters.forEach { $0.resume() }
        }
        if case .notConfigured(let problem) = setup {
            state = .notConfigured(problem)
            return
        }
        if await restoreAtLaunch() { await reconcileOwedCode() }
    }

    /// The launch restore: asks the SDK for its session, then loads what the app kept, or drops it. Runs from
    /// `start()`, and again from `resume()` while the launch couldn't tell (`launchUndecided`).
    private func restoreAtLaunch() async -> Bool {
        guard case .configured(let google, _) = setup else { return false }
        if !canShowCachedMailAtLaunch {
            await endSession(nil)
            return false
        }
        let epoch = sessionEpoch
        let restored: Result<Bool, GoogleSignInClientError>
        do throws(GoogleSignInClientError) {
            restored = .success(try await google.restorePreviousSignIn())
        } catch {
            restored = .failure(error)
        }
        // A sign-out while the restore was out ends what it would restore.
        guard epoch == sessionEpoch, state == .starting else { return false }
        let restoredState: AuthState
        do throws(GoogleSignInClientError) {
            restoredState = try restored.get() ? .signedIn : .signedOut(nil)
        } catch .needsSignIn {
            await endSession(.sessionEnded)
            return false
        } catch .cancelled {
            restoredState = .signedOut(nil)
        } catch {
            // A session is kept and Google hasn't said it is gone: stay signed in and retry later.
            log.notice("couldn't restore the session now: \(logDescription(of: error), privacy: .public)")
            restoredState = .signedInCantRefresh
        }
        guard restoredState == .signedOut(nil) else {
            state = restoredState
            if restoredState == .signedIn { grantedScopes = google.grantedScopes }
            return await loadKeptSession()
        }
        await dropWhatIsLeftAtLaunch()
        return false
    }

    /// Recovers the Google session and retries an owed service code. Once the session is recovered,
    /// `onSessionReady` can use Gmail while the separate service hand-off runs.
    public func resume(onSessionReady: (@MainActor () async -> Void)? = nil) async {
        guard started else { return }
        if launchUndecided, state == .starting {
            launchUndecided = false
            guard await restoreAtLaunch() else { return }
        } else {
            guard isSignedIn else { return }
            if isWaitingForKeychain {
                guard await loadKeptSession() else { return }
            }
            // While Link's or the add-scopes sheet is up, a refresh would only wait behind it.
            if state == .signedInCantRefresh, !googleSheetIsOut {
                _ = try? await accessToken()
            }
        }
        guard isSignedIn else { return }
        async let handOff: Void = reconcileOwedCode()
        await onSessionReady?()
        await handOff
    }

    /// Runs Google's sign-in, then hands the server auth code to the service. Sign-in completes even when the
    /// service can't be reached (FR-38): the code is kept in the Keychain and posted again until its deadline.
    public func signIn() async {
        // While Link's call is out (its sheet up, then a sign-out), this sheet would only queue behind it.
        guard case .configured(let google, _) = setup, !googleSheetIsOut else { return }
        switch state {
        case .signedOut: break
        // While .starting, the restore's answer would overwrite this sign-in's state.
        case .starting, .signingIn, .signedIn, .signedInCantRefresh, .notConfigured: return
        }
        state = .signingIn
        let epoch = sessionEpoch
        // A new session must not open on an older one's data: wait for a sign-out hook still running, then
        // clear what an older session left.
        await waitForSignOutHook()
        guard epoch == sessionEpoch, state == .signingIn else { return }
        let needsCleanup: Bool
        switch read(KeptSession.self, at: Self.sessionKey) {
        case .absent: needsCleanup = cleanupPending
        case .value, .garbled, .unreadable: needsCleanup = true
        }
        if needsCleanup {
            log.notice("clearing the previous account's data before sign-in")
            let cleared = await clearAccountData()
            guard epoch == sessionEpoch, state == .signingIn else { return }
            guard cleared else {
                state = .signedOut(Self.cleanupFailed)
                return
            }
        }
        let result: GoogleSignInResult
        do throws(GoogleSignInClientError) {
            result = try await google.signIn(scopes: AuthScopes.requested, hint: nil)
        } catch .cancelled {
            guard epoch == sessionEpoch, state == .signingIn else { return }
            state = .signedOut(nil)
            return
        } catch {
            guard epoch == sessionEpoch, state == .signingIn else { return }
            state = .signedOut(Self.notice(for: error))
            return
        }
        guard epoch == sessionEpoch, state == .signingIn else { return }
        guard let picked = result.account else {
            // The record must name the session's account (see `start()`), so a sign-in without one isn't kept.
            log.error("sign-in returned no account ID")
            google.signOut()
            state = .signedOut(.failed(Self.noAccountMessage))
            return
        }
        sessionEpoch += 1
        account = picked
        grantedScopes = result.grantedScopes
        if lacksGmailAccess { log.notice("sign-in didn't grant the Gmail scope; no sync until it is granted") }
        state = .signedIn
        await handOffNewCode(result.serverAuthCode)
    }

    /// Gets a fresh server auth code for a service that doesn't hold the sign-in. The SDK only mints one in an
    /// interactive sign-in, so this shows Google's sheet again, with the session's account as the hint. A
    /// different account is refused: its code isn't posted, and the session and the app's data stay as they are.
    /// Does nothing while a Link is out.
    public func linkService() async {
        guard case .configured(let google, _) = setup, isSignedIn, !googleSheetIsOut else { return }
        guard case .notLinked = handOff, let expected = account else { return }
        isLinking = true
        let epoch = sessionEpoch
        // Queued behind any call still out (`SerialGoogleClient`); a sign-out meanwhile drops it before it reaches
        // Google, and it answers `cancelled`. Nothing between here and the reset below can throw, and the call runs
        // in a task of its own, so `isLinking` is reset however Link's caller ends.
        let answer: Result<GoogleSignInResult, GoogleSignInClientError>
        do throws(GoogleSignInClientError) {
            answer = .success(try await google.signIn(scopes: AuthScopes.requested, hint: expected.email))
        } catch {
            answer = .failure(error)
        }
        // Google has answered: the new code's post below doesn't hold tokens back.
        isLinking = false
        let result: GoogleSignInResult
        do throws(GoogleSignInClientError) {
            result = try answer.get()
        } catch .cancelled {
            return
        } catch {
            guard epoch == sessionEpoch, isSignedIn else { return }
            if case .failed(let message) = Self.notice(for: error) {
                // The hand-off ends here with the Link's error: an older post or status check still out is
                // dropped when it answers.
                supersedeHandOff()
                setNotLinked(message)
            }
            return
        }
        // The session ended (or another began) while Google's sheet was up: this answer belongs to neither.
        guard epoch == sessionEpoch, isSignedIn else { return }
        guard result.account?.userID == expected.userID else {
            log.error("Link returned a different Google account; its code isn't posted")
            // The SDK now holds the other account. An older code's post or status check still in flight must
            // not mark the service linked (Link would be hidden while no token goes out), so its answer is
            // dropped: a new generation, and the old code and timers are gone.
            supersedeHandOff()
            setNotLinked(Self.differentAccountReason(picked: result.account, expected: expected))
            return
        }
        if let scopes = result.grantedScopes { grantedScopes = scopes }
        state = .signedIn
        await handOffNewCode(result.serverAuthCode)
    }

    /// Asks Google again for the scopes the app needs, on Google's consent sheet for the session's account
    /// (GoogleSignIn's add-scopes flow). For when the account didn't grant the Gmail scope: the box left unticked on
    /// the consent page, or Gmail refusing the token for a missing scope. True if Google now reports every scope
    /// granted.
    ///
    /// When the sheet grants the scope and returns a new server auth code while the service doesn't hold the
    /// sign-in, the code is handed to the service as sign-in's is (`handOffNewCode`). That is the unticked-box case:
    /// the service refused sign-in's code for lacking `gmail.modify` (`scope_refused`, docs/service.md, "Checks
    /// before anything is stored"), so one sheet leaves the app both syncing and linked. A code sign-in left owed
    /// lacks the scope too, so the new one replaces it. A service that holds the sign-in already keeps it, and a code
    /// without the scope isn't posted, since the service would only refuse it again.
    @discardableResult
    public func requestGmailAccess() async -> Bool {
        guard case .configured(let google, _) = setup, isSignedIn, !googleSheetIsOut, let expected = account else {
            return false
        }
        isRequestingAccess = true
        let epoch = sessionEpoch
        // Queued behind any call still out, like Link; nothing between here and the reset below throws.
        let answer: Result<GoogleSignInResult, GoogleSignInClientError>
        do throws(GoogleSignInClientError) {
            answer = .success(try await google.addScopes(AuthScopes.requested))
        } catch {
            answer = .failure(error)
        }
        isRequestingAccess = false
        // The session ended (or another began) while the sheet was up: the answer belongs to neither.
        guard epoch == sessionEpoch, isSignedIn else { return false }
        switch answer {
        case .failure(.needsSignIn):
            await endSession(.sessionEnded)
            return false
        case .failure(let error):
            log.notice("asking Google for Gmail access didn't finish: \(logDescription(of: error), privacy: .public)")
            return false
        case .success(let result):
            guard result.account?.userID == expected.userID else {
                log.error("the add-scopes sheet answered for another Google account; its scopes are ignored")
                return false
            }
            if let scopes = result.grantedScopes { grantedScopes = scopes }
            guard !lacksGmailAccess else { return false }
            if record != .linked, let code = result.serverAuthCode, !code.isEmpty {
                log.notice("the add-scopes sheet granted the Gmail scope; its code goes to the mail service")
                await handOffNewCode(code)
            }
            return true
        }
    }

    /// The user's sign-out.
    public func signOut() async {
        await endSession(nil)
    }

    /// Passes on Google's redirect back into the app.
    @discardableResult
    public func handle(_ url: URL) -> Bool {
        guard case .configured(let google, _) = setup else { return false }
        return google.handle(url)
    }

    // MARK: - Launch

    /// With a session: reads what the app kept for it, and loads the hand-off. False if it loaded nothing: the
    /// Keychain couldn't be read (the session stays, and `resume()` reads again), or the session was ended.
    private func loadKeptSession() async -> Bool {
        let kept: KeptSession
        switch read(KeptSession.self, at: Self.sessionKey) {
        case .unreadable:
            waitForKeychain()
            return false
        case .absent, .garbled:
            // The record names the account this session and the app's data are for. Without it the app can't
            // tell whose session the SDK restored, so the session ends rather than adopt whichever it is.
            log.error("a session with no readable record of its account; ending it")
            await endSession(.sessionEnded)
            return false
        case .value(let value):
            kept = value
        }
        guard let keptAccount = kept.account else {
            log.error("a session record that names no account; ending the session")
            await endSession(.sessionEnded)
            return false
        }
        let owed: OwedCode?
        switch read(OwedCode.self, at: Self.owedCodeKey) {
        case .unreadable:
            waitForKeychain()
            return false
        case .garbled:
            // Unreadable, such as an older build's format: its age is unknown, so drop it.
            forgetOwedCode()
            owed = nil
        case .absent:
            owed = nil
        case .value(let value):
            owed = value
        }
        isWaitingForKeychain = false
        loadHandOff(kept, account: keptAccount, owed: owed)
        if case .configured(let google, _) = setup { noticeHeldAccount(google.currentAccount) }
        return true
    }

    /// The Keychain didn't answer: keep the session, load nothing, and read again on `resume()`.
    private func waitForKeychain() {
        log.notice("the Keychain couldn't be read; the session stays and is read again later")
        isWaitingForKeychain = true
        state = .signedInCantRefresh
    }

    /// At launch with no session in the SDK: what the app kept belongs to a session that has ended. A record
    /// still there means that session's data may not have been cleared (the app was stopped during the sign-out
    /// hook, say), so the hook runs before the record is deleted. Stays `.starting` until then.
    private func dropWhatIsLeftAtLaunch() async {
        var notice: SignInNotice?
        switch read(KeptSession.self, at: Self.sessionKey) {
        case .absent:
            forgetOwedCode()
        case .value, .garbled:
            forgetOwedCode()
            log.notice("a session record is left without a session; clearing the app's data")
            if !(await clearAccountData()) { notice = Self.cleanupFailed }
        case .unreadable where !isProtectedDataAvailable():
            // Before the first unlock the SDK can't read its own Keychain entry either (GoogleSignIn 10.1.0's
            // `hasPreviousSignIn` answers NO), so its "no session" says nothing. Stay `.starting`, keep everything,
            // and run the restore again on `resume()`.
            log.notice("protected data is unavailable; the launch restore waits for resume()")
            launchUndecided = true
            return
        case .unreadable:
            // Protected data is available, so the SDK's "no session" stands. Whether a record is left can't be
            // told now; the next sign-in reads it again before it begins.
            forgetOwedCode()
        }
        // A sign-out during the hook already left the app signed out.
        if state == .starting { state = .signedOut(notice) }
    }

    // MARK: - Sign-out

    /// The one way a session ends, for the user's sign-out and for a grant Google says is gone: forgets the SDK's
    /// session, stops and forgets the hand-off and its code, then clears the app's data through the hook, and
    /// only then deletes the session record. Runs once per session: an ended session isn't ended again.
    private func endSession(_ notice: SignInNotice?) async {
        guard case .configured(let google, _) = setup else { return }
        switch state {
        case .signedOut, .notConfigured: return
        case .starting, .signingIn, .signedIn, .signedInCantRefresh: break
        }
        generation += 1
        sessionEpoch += 1
        cancelHandOffWork()
        keepCleanupMarker()
        google.signOut()
        forgetOwedCode()
        record = .none
        account = nil
        grantedScopes = nil
        inFlight = false
        isWaitingForKeychain = false
        launchUndecided = false
        state = .signedOut(notice)
        let epoch = sessionEpoch
        let cleared = await clearAccountData()
        if !cleared, epoch == sessionEpoch, state == .signedOut(notice) {
            state = .signedOut(Self.cleanupFailed)
        }
    }

    private static let cleanupFailed = SignInNotice.failed(
        "Pillar couldn’t clear the previous account’s mail. Try signing in again to retry.")

    /// Runs after any previous wipe. The session record stays until the hook succeeds, so launch or sign-in
    /// can finish a failed or interrupted cleanup before an account can use the store.
    private func clearAccountData() async -> Bool {
        let epoch = sessionEpoch
        let previous = hookRun
        let run = Task { @MainActor in
            _ = await previous?.value
            if epoch == self.sessionEpoch { self.keepCleanupMarker() }
            do {
                try await self.onSignOut()
            } catch {
                self.log.error("couldn't clear the account's data: \(logDescription(of: error), privacy: .public)")
                return false
            }
            if epoch == self.sessionEpoch {
                self.cleanupPending = false
                self.forgetSessionRecord()
            }
            return true
        }
        hookRun = run
        let cleared = await run.value
        if hookRun == run { hookRun = nil }
        return cleared
    }

    /// Set before the wipe starts, even when there is no saved account record.
    private func keepCleanupMarker() {
        cleanupPending = true
        var marker: KeptSession
        switch read(KeptSession.self, at: Self.sessionKey) {
        case .value(let kept):
            guard kept.cleanupPending != true else { return }
            marker = kept
        case .absent, .garbled:
            marker = KeptSession(account: nil, handOff: .notLinked("Account cleanup pending"))
        case .unreadable:
            return
        }
        marker.cleanupPending = true
        do {
            try secrets.write(try JSONEncoder().encode(marker), for: Self.sessionKey)
        } catch {
            log.error("couldn't keep the account cleanup marker: \(logDescription(of: error), privacy: .public)")
        }
    }

    /// Returns once the sign-out hook's run that is going now, if any, has finished. For a caller that must not
    /// go on while the app's data is still being cleared, such as a Debug scenario switch replacing this model.
    public func waitForSignOutHook() async {
        if let run = hookRun { _ = await run.value }
    }

    /// The SDK keeps one session. If it holds another account than this session's, no token goes out
    /// (`accessToken()`), so the service mustn't read as linked or owed with Link hidden: the hand-off ends as
    /// when Link picks another account. Nothing changes when it is already not linked, since Link is offered.
    private func noticeHeldAccount(_ held: GoogleAccount?) {
        guard let held, let account, held.userID != account.userID else { return }
        switch record {
        case .linked, .owed:
            log.error("the SDK holds another Google account than this session's; the service reads not linked")
            supersedeHandOff()
            setNotLinked(Self.differentAccountReason(picked: held, expected: account))
        case .none, .notLinked:
            break
        }
    }

    // MARK: - Hand-off

    /// Starts the hand-off of a code a sign-in just returned.
    private func handOffNewCode(_ code: String?) async {
        generation += 1
        cancelHandOffWork()
        failedPosts = 0
        inFlight = false
        guard let code, !code.isEmpty else {
            log.error("sign-in returned no server auth code")
            forgetOwedCode()
            setNotLinked("Google gave no code for the mail service.")
            return
        }
        let owed = OwedCode(code: code, issuedAt: clock.now())
        do {
            try secrets.write(try JSONEncoder().encode(owed), for: Self.owedCodeKey)
            owedIsKept = true
        } catch {
            log.error("couldn't keep the server auth code in the Keychain: \(logDescription(of: error), privacy: .public)")
            owedIsKept = false
        }
        setRecord(.owed(owed))
        scheduleDeadline(for: owed)
        await post(owed)
    }

    /// With a session, once both Keychain entries were read: sets the hand-off from them. An owed code wins;
    /// otherwise the session record says linked or not linked. A record still waiting on a code that is gone
    /// reads as not linked, so Settings offers Link when the app can't show the service has the sign-in.
    private func loadHandOff(_ kept: KeptSession, account keptAccount: GoogleAccount, owed: OwedCode?) {
        account = keptAccount
        if let owed {
            generation += 1
            owedIsKept = true
            failedPosts = 0
            setRecord(.owed(owed))
            return
        }
        switch kept.handOff {
        case .linked: setRecord(.linked)
        case .notLinked(let reason): setRecord(.notLinked(reason))
        case .pending: setRecord(.notLinked(Self.lostReason))
        }
    }

    /// At launch, on foreground and on network return: drops an owed code past its deadline, otherwise posts it
    /// (unless a post is already in flight) and makes sure its deadline is scheduled.
    private func reconcileOwedCode() async {
        guard case .owed(let owed) = record else { return }
        // A code issued in the future means the clock moved back since: its real age is unknown, so drop it.
        guard clock.now() < owed.deadline, owed.issuedAt <= clock.now() else { return expire() }
        if deadlineWork == nil { scheduleDeadline(for: owed) }
        guard !inFlight else { return }
        await post(owed)
    }

    /// Posts the owed code once and applies the answer, unless a newer generation started meanwhile.
    private func post(_ owed: OwedCode) async {
        guard case .configured(_, let service) = setup else { return }
        let postGeneration = generation
        inFlight = true
        let answer: MailServiceError?
        do throws(MailServiceError) {
            try await service.postAuthCode(owed.code)
            answer = nil
        } catch {
            answer = error
        }
        guard postGeneration == generation else { return }
        inFlight = false
        // An answer after the deadline changes nothing: the code has expired, even if the timer hasn't run yet.
        guard clock.now() < owed.deadline else { return expire() }

        switch answer {
        case nil:
            link()
            log.info("mail service took the server auth code")
        case let error? where error.isReplay:
            // Seen within the hour: taken after a post that timed out, or refused. Ask the service which.
            forgetOwedCode()
            cancelHandOffWork()
            inFlight = true
            await confirmWithStatus(generation: postGeneration)
        case let error? where error.isRetryable:
            guard case .owed = record else { return } // the deadline ended it while in flight
            failedPosts += 1
            guard owedIsKept, clock.now() < owed.deadline else {
                if owedIsKept { return expire() }
                forgetOwedCode()
                cancelHandOffWork()
                return setNotLinked(Self.handOffMessage(for: error))
            }
            scheduleRetry(for: owed)
            log.notice("mail service unreachable; the server auth code is owed")
        case let error?:
            forgetOwedCode()
            cancelHandOffWork()
            setNotLinked(Self.handOffMessage(for: error))
            log.error("mail service refused the server auth code: \(logDescription(of: error), privacy: .public)")
        }
    }

    /// After a replayed code, the service holds the sign-in only if its status says it is signed in.
    private func confirmWithStatus(generation checked: Int) async {
        guard case .configured(_, let service) = setup else { return }
        let signedIn: Bool?
        do throws(MailServiceError) {
            signedIn = try await service.authStatus().signedIn
        } catch {
            signedIn = nil
        }
        guard checked == generation else { return }
        inFlight = false
        // As for a post: after the code's deadline the answer changes nothing.
        if case .owed(let owed) = record, clock.now() >= owed.deadline { return expire() }
        switch signedIn {
        case true?: link()
        case false?: setNotLinked("The mail service had already seen this code and isn't signed in.")
        case nil: setNotLinked("The mail service had already seen this code, and its status couldn't be read.")
        }
    }

    /// Schedules the next retry, if it lands before the deadline.
    private func scheduleRetry(for owed: OwedCode) {
        retryWork?.cancel()
        retryWork = nil
        guard failedPosts <= Self.retryDelays.count else { return }
        let at = clock.now().addingTimeInterval(Self.retryDelays[failedPosts - 1])
        guard at < owed.deadline else { return }
        let scheduled = generation
        retryWork = clock.schedule(at) { [weak self] in
            guard let self, scheduled == self.generation else { return }
            self.retryWork = nil
            guard case .owed(let current) = self.record, !self.inFlight else { return }
            // A retry never goes out at or after the deadline, even one that slept through it.
            guard self.clock.now() < current.deadline else { return self.expire() }
            await self.post(current)
        }
    }

    /// Schedules the deadline: the code is dropped then, whatever else is going on.
    private func scheduleDeadline(for owed: OwedCode) {
        deadlineWork?.cancel()
        let scheduled = generation
        deadlineWork = clock.schedule(owed.deadline) { [weak self] in
            guard let self, scheduled == self.generation else { return }
            self.deadlineWork = nil
            guard case .owed = self.record else { return }
            self.expire()
        }
    }

    /// Ends an owed hand-off at its deadline. A new generation, so a post or status check still in flight is
    /// dropped when it answers.
    private func expire() {
        generation += 1
        inFlight = false
        forgetOwedCode()
        cancelHandOffWork()
        setNotLinked(Self.expiredReason)
        log.notice("owed server auth code expired; dropped")
    }

    private func link() {
        forgetOwedCode()
        cancelHandOffWork()
        setRecord(.linked)
    }

    private func setNotLinked(_ reason: String) {
        setRecord(.notLinked(reason))
    }

    /// Ends the current hand-off so nothing of it applies any more: a post or status check still in flight, a
    /// retry or the deadline timer. Its code is deleted.
    private func supersedeHandOff() {
        generation += 1
        cancelHandOffWork()
        forgetOwedCode()
        inFlight = false
        failedPosts = 0
    }

    /// Sets the hand-off and keeps it, with the session's account, in the Keychain.
    private func setRecord(_ new: HandOffRecord) {
        record = new
        persistSessionRecord()
    }

    private func persistSessionRecord() {
        let handOff: KeptSession.HandOff
        switch record {
        case .none: return
        case .owed: handOff = .pending
        case .linked: handOff = .linked
        case .notLinked(let reason): handOff = .notLinked(reason)
        }
        do {
            try secrets.write(try JSONEncoder().encode(KeptSession(account: account, handOff: handOff)), for: Self.sessionKey)
        } catch {
            log.error("couldn't keep the session record: \(logDescription(of: error), privacy: .public)")
        }
    }

    /// Reads and decodes one Keychain entry, telling a read error apart from an entry that is absent or garbled.
    private func read<Value: Decodable>(_ type: Value.Type, at key: String) -> KeychainRead<Value> {
        let data: Data?
        do {
            data = try secrets.read(key)
        } catch {
            log.error("couldn't read \(key, privacy: .public): \(logDescription(of: error), privacy: .public)")
            return .unreadable
        }
        guard let data else { return .absent }
        guard let value = try? JSONDecoder().decode(Value.self, from: data) else { return .garbled }
        return .value(value)
    }

    private func forgetSessionRecord() {
        do {
            try secrets.delete(Self.sessionKey)
        } catch {
            log.error("couldn't delete the session record: \(logDescription(of: error), privacy: .public)")
        }
    }

    private func cancelHandOffWork() {
        retryWork?.cancel()
        retryWork = nil
        deadlineWork?.cancel()
        deadlineWork = nil
    }

    private func forgetOwedCode() {
        owedIsKept = false
        do {
            try secrets.delete(Self.owedCodeKey)
        } catch {
            log.error("couldn't delete the owed code: \(logDescription(of: error), privacy: .public)")
        }
    }

    // MARK: - Messages

    public static func notice(for error: GoogleSignInClientError) -> SignInNotice? {
        switch error {
        case .cancelled: nil
        case .needsSignIn: .sessionEnded
        case .unavailable("com.google.GIDSignIn", -2): // `GoogleErrorClassifier.keychainCode`: the save failed
            .failed("Pillar couldn't save the sign-in to the Keychain (com.google.GIDSignIn -2). Try again.")
        case .unavailable(let domain, let code):
            .failed("Couldn't reach Google (\(domain) \(code)). Check the connection and try again.")
        case .failed(let domain, let code):
            .failed("Sign-in didn't finish (\(domain) \(code)). Try again.")
        }
    }

    static func handOffMessage(for error: MailServiceError) -> String {
        switch error {
        case .unreachable:
            "The mail service couldn't be reached, and the code couldn't be kept to try again."
        case .refused(let status, let reason):
            "The mail service refused this sign-in (\(reason ?? String(status)))."
        }
    }
}

/// The Gmail client's token provider (`PillarSync.AccessTokenProvider`).
///
/// - `AccessTokenError.needsSignIn`: signed out (none was kept, or the session ended, such as when Google says
///   the grant is gone), signing in, or not configured.
/// - `AccessTokenError.missingGmailAccess`: Google says the account didn't grant the Gmail scope
///   (`lacksGmailAccess`); `requestGmailAccess()` asks for it again.
/// - `AccessTokenError.refreshUnavailable`: a session may stand but no token can be had now. While the launch
///   restore is still out (`.starting`); while the Keychain couldn't be read (`isWaitingForKeychain`); while a
///   Link or the add-scopes sheet is out; when Google can't be reached; and while the SDK holds another account than this session's
///   (after Link picked another; Link with the right one ends that).
extension AuthModel: AccessTokenProvider {
    public func accessToken() async throws -> String {
        guard case .configured(let google, _) = setup else { throw AccessTokenError.needsSignIn }
        switch state {
        case .notConfigured, .signedOut, .signingIn:
            throw AccessTokenError.needsSignIn
        case .starting:
            // The launch restore hasn't answered: a session may be kept, so this isn't a sign-out.
            throw AccessTokenError.refreshUnavailable
        case .signedIn, .signedInCantRefresh:
            break
        }
        // While Link's call is out, a refresh would wait behind Google's sheet: answer at once instead.
        // Without a readable record the session's account is unknown, so no token can be checked against it.
        guard !googleSheetIsOut, let account else { throw AccessTokenError.refreshUnavailable }
        let epoch = sessionEpoch
        let token: String
        do throws(GoogleSignInClientError) {
            token = try await google.freshAccessToken()
        } catch .needsSignIn {
            // A refresh asked for in an ended session says nothing about the current one.
            guard epoch == sessionEpoch else { throw Self.staleAnswer(isSignedIn: isSignedIn) }
            await endSession(.sessionEnded)
            throw AccessTokenError.needsSignIn
        } catch {
            guard epoch == sessionEpoch else { throw Self.staleAnswer(isSignedIn: isSignedIn) }
            if state == .signedIn { state = .signedInCantRefresh }
            throw AccessTokenError.refreshUnavailable
        }
        guard epoch == sessionEpoch else { throw Self.staleAnswer(isSignedIn: isSignedIn) }
        if state == .signedInCantRefresh { state = .signedIn }
        // Only the session's own account's token goes out. The SDK keeps one session, and Link may have replaced
        // it with another account; then none goes out until Link picks this session's account again.
        guard google.currentAccount?.userID == account.userID else {
            log.error("the SDK holds another Google account than this session's; no access token until Link")
            noticeHeldAccount(google.currentAccount)
            throw AccessTokenError.refreshUnavailable
        }
        // Google's answer to the refresh says which scopes the grant holds now. Without the Gmail scope every Gmail
        // call would be refused, so none is made.
        if let scopes = google.grantedScopes { grantedScopes = scopes }
        guard !lacksGmailAccess else { throw AccessTokenError.missingGmailAccess }
        return token
    }

    /// What a caller is told when its refresh was asked for in a session that has since ended.
    private static func staleAnswer(isSignedIn: Bool) -> AccessTokenError {
        isSignedIn ? .refreshUnavailable : .needsSignIn
    }
}
