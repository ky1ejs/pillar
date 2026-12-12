import Foundation
import Observation
import PillarSync
import os

/// Where sign-in stands.
enum AuthState: Equatable, Sendable {
    /// Restoring the last session at launch.
    case starting
    /// The build has no usable Google client IDs or service URL, so sign-in can't start.
    case notConfigured(ConfigProblem)
    /// No session: none was kept, or Google says the grant is gone.
    case signedOut(SignInNotice?)
    case signingIn
    /// Signed in, with a session Google last refreshed fine.
    case signedIn
    /// Signed in, but Google couldn't be reached to restore or refresh the session (offline, say). The app works
    /// from what it keeps; `resume()` tries again on foreground and when the network returns.
    case signedInCantRefresh
}

/// What the sign-in screen says above its button.
enum SignInNotice: Equatable, Sendable {
    /// The last sign-in failed; the message says why.
    case failed(String)
    /// Google refused the kept session: revoked or expired.
    case sessionEnded
}

/// Where handing the server auth code to the mail service stands, as Settings shows it.
enum HandOffState: Equatable, Sendable {
    /// Signed out: nothing to hand off. A session always has one of the other states.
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
/// local store wires its clear here.
typealias SignOutHook = @MainActor () async -> Void

/// What sign-in runs on: the clients when the build is configured, or why it isn't.
enum AuthSetup {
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
/// | (launch)   | R pending but no code                                        | not linked (lost)                        |
/// | (launch)   | no readable R, or R names no account                         | none: the session is ended (whose is it?) |
/// | any        | sign-out, or Google says the grant is gone                   | none; code and R deleted, work cancelled |
/// | none       | app relaunched                                               | none; any code or R left is deleted      |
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
/// Google's SDK keeps one session, and an interactive sign-in replaces it with the account picked. So when
/// Link picks another account, its code isn't posted and the record keeps the session's account, and
/// `accessToken()` gives no token while the SDK holds another account than the record's. The session's account
/// is always known while signed in: a sign-in without one isn't kept, and a launch without it ends the session.
@MainActor
@Observable
final class AuthModel {
    private(set) var state: AuthState = .starting

    /// What the hand-off record means at the current time.
    var handOff: HandOffState {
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
    static let expiredReason = "The mail service couldn't be reached before the sign-in code expired."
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

    private var record: HandOffRecord = .none
    private var inFlight = false
    /// The account this session is for. From the kept record, or the first account seen.
    @ObservationIgnored private var account: GoogleAccount?

    @ObservationIgnored private let setup: AuthSetup
    @ObservationIgnored private let secrets: any SecretStore
    @ObservationIgnored private let onSignOut: SignOutHook
    @ObservationIgnored private let clock: AuthClock
    @ObservationIgnored private var started = false
    /// Bumped by each new code, by a Link that picked another account, and by sign-out; work of an older
    /// generation does nothing.
    @ObservationIgnored private var generation = 0
    /// Bumped when a session begins (a sign-in) or ends (sign-out, a revoked grant). An answer from Google that
    /// was asked for in an older session (a refresh, a Link) is dropped.
    @ObservationIgnored private var sessionEpoch = 0
    /// Whether the current owed code is in the Keychain, so it can wait for a retry.
    @ObservationIgnored private var owedIsKept = false
    @ObservationIgnored private var failedPosts = 0
    @ObservationIgnored private var deadlineWork: ScheduledWork?
    @ObservationIgnored private var retryWork: ScheduledWork?
    @ObservationIgnored private let log = Logger(subsystem: "dev.kylejs.pillar", category: "auth")

    init(setup: AuthSetup, secrets: any SecretStore, clock: AuthClock = .system, onSignOut: @escaping SignOutHook) {
        self.setup = setup
        self.secrets = secrets
        self.clock = clock
        self.onSignOut = onSignOut
    }

    /// Whether there is a session, refreshable right now or not. The main view shows while this holds.
    var isSignedIn: Bool {
        state == .signedIn || state == .signedInCantRefresh
    }

    #if DEBUG
    /// Whether sign-in runs on the fake Google client. For tests.
    var usesFakeGoogle: Bool {
        if case .configured(let google, _) = setup { return google is FakeGoogleSignInClient }
        return false
    }

    /// Whether secrets go to the app's own Keychain service. For tests, which never write there.
    var keepsSecretsInTheAppKeychain: Bool {
        (secrets as? KeychainSecretStore)?.service == KeychainSecretStore.appService
    }
    #endif

    /// Whether a retry of the owed code is scheduled. For tests.
    var hasScheduledRetry: Bool { retryWork != nil }

    /// Restores the last session, then deals with a code still owed to the service. Runs once per launch.
    func start() async {
        guard !started else { return }
        started = true
        guard case .configured(let google, _) = setup else {
            if case .notConfigured(let problem) = setup { state = .notConfigured(problem) }
            return
        }
        let epoch = sessionEpoch
        let restored: Result<Bool, GoogleSignInClientError>
        do throws(GoogleSignInClientError) {
            restored = .success(try await google.restorePreviousSignIn())
        } catch {
            restored = .failure(error)
        }
        // A sign-out while the restore was out ends what it would restore.
        guard epoch == sessionEpoch, state == .starting else { return }
        do throws(GoogleSignInClientError) {
            state = try restored.get() ? .signedIn : .signedOut(nil)
        } catch .needsSignIn {
            await endSession(.sessionEnded)
            return
        } catch .cancelled {
            state = .signedOut(nil)
        } catch {
            // A session is kept and Google hasn't said it is gone: stay signed in and retry later.
            log.notice("couldn't restore the session now: \(String(describing: error), privacy: .public)")
            state = .signedInCantRefresh
        }
        if isSignedIn {
            // The record names the account this session and the app's data are for. Without it the app can't
            // tell whose session the SDK restored, so the session ends rather than adopt whichever it is.
            guard let kept = loadSessionRecord(), let keptAccount = kept.account else {
                log.error("a session with no readable record of its account; ending it")
                await endSession(.sessionEnded)
                return
            }
            loadHandOff(kept, account: keptAccount)
            await reconcileOwedCode()
        } else {
            forgetOwedCode()
            forgetSessionRecord()
        }
    }

    /// Tries again what is waiting on the network: refreshing the session, and an owed code (or ends it if its
    /// deadline passed while the app was suspended). The app calls it on foreground and when the network returns.
    func resume() async {
        guard started, isSignedIn else { return }
        if state == .signedInCantRefresh {
            _ = try? await accessToken()
        }
        guard isSignedIn else { return }
        await reconcileOwedCode()
    }

    /// Runs Google's sign-in, then hands the server auth code to the service. Sign-in completes even when the
    /// service can't be reached (FR-38): the code is kept in the Keychain and posted again until its deadline.
    func signIn() async {
        guard case .configured(let google, _) = setup else { return }
        switch state {
        case .signedOut: break
        // While .starting, the restore's answer would overwrite this sign-in's state.
        case .starting, .signingIn, .signedIn, .signedInCantRefresh, .notConfigured: return
        }
        state = .signingIn
        let result: GoogleSignInResult
        do throws(GoogleSignInClientError) {
            result = try await google.signIn(scopes: AuthScopes.requested, hint: nil)
        } catch .cancelled {
            state = .signedOut(nil)
            return
        } catch {
            state = .signedOut(Self.notice(for: error))
            return
        }
        guard state == .signingIn else { return }
        guard let picked = result.account else {
            // The record must name the session's account (see `start()`), so a sign-in without one isn't kept.
            log.error("sign-in returned no account ID")
            google.signOut()
            state = .signedOut(.failed(Self.noAccountMessage))
            return
        }
        sessionEpoch += 1
        account = picked
        state = .signedIn
        await handOffNewCode(result.serverAuthCode)
    }

    /// Gets a fresh server auth code for a service that doesn't hold the sign-in. The SDK only mints one in an
    /// interactive sign-in, so this shows Google's sheet again, with the session's account as the hint. A
    /// different account is refused: its code isn't posted, and the session and the app's data stay as they are.
    func linkService() async {
        guard case .configured(let google, _) = setup, isSignedIn else { return }
        guard case .notLinked = handOff, let expected = account else { return }
        let epoch = sessionEpoch
        let result: GoogleSignInResult
        do throws(GoogleSignInClientError) {
            result = try await google.signIn(scopes: AuthScopes.requested, hint: expected.email)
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
        state = .signedIn
        await handOffNewCode(result.serverAuthCode)
    }

    /// The user's sign-out.
    func signOut() async {
        await endSession(nil)
    }

    /// Passes on Google's redirect back into the app.
    @discardableResult
    func handle(_ url: URL) -> Bool {
        guard case .configured(let google, _) = setup else { return false }
        return google.handle(url)
    }

    // MARK: - Sign-out

    /// The one way a session ends, for the user's sign-out and for a grant Google says is gone: forgets the SDK's
    /// session, stops and forgets the hand-off and its Keychain entry, then clears the app's data through the
    /// hook. Runs once per session: an ended session isn't ended again.
    private func endSession(_ notice: SignInNotice?) async {
        guard case .configured(let google, _) = setup else { return }
        switch state {
        case .signedOut, .notConfigured: return
        case .starting, .signingIn, .signedIn, .signedInCantRefresh: break
        }
        generation += 1
        sessionEpoch += 1
        cancelHandOffWork()
        google.signOut()
        forgetOwedCode()
        forgetSessionRecord()
        record = .none
        account = nil
        inFlight = false
        state = .signedOut(notice)
        await onSignOut()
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
            log.error("couldn't keep the server auth code in the Keychain: \(String(describing: error), privacy: .public)")
            owedIsKept = false
        }
        setRecord(.owed(owed))
        scheduleDeadline(for: owed)
        await post(owed)
    }

    /// At launch, with a session: reads the hand-off from the Keychain. An owed code wins; otherwise the session
    /// record says linked or not linked. A record still waiting on a code that is gone, or no record at all,
    /// reads as not linked, so Settings always offers Link when the app can't show the service has the sign-in.
    private func loadHandOff(_ kept: KeptSession, account keptAccount: GoogleAccount) {
        account = keptAccount
        if let owed = loadOwedCode() {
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
            log.error("mail service refused the server auth code: \(String(describing: error), privacy: .public)")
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
            log.error("couldn't keep the session record: \(String(describing: error), privacy: .public)")
        }
    }

    private func loadSessionRecord() -> KeptSession? {
        let data: Data?
        do {
            data = try secrets.read(Self.sessionKey)
        } catch {
            log.error("couldn't read the session record: \(String(describing: error), privacy: .public)")
            return nil
        }
        guard let data else { return nil }
        guard let kept = try? JSONDecoder().decode(KeptSession.self, from: data) else {
            forgetSessionRecord()
            return nil
        }
        return kept
    }

    private func forgetSessionRecord() {
        do {
            try secrets.delete(Self.sessionKey)
        } catch {
            log.error("couldn't delete the session record: \(String(describing: error), privacy: .public)")
        }
    }

    private func cancelHandOffWork() {
        retryWork?.cancel()
        retryWork = nil
        deadlineWork?.cancel()
        deadlineWork = nil
    }

    private func loadOwedCode() -> OwedCode? {
        let data: Data?
        do {
            data = try secrets.read(Self.owedCodeKey)
        } catch {
            log.error("couldn't read the owed code: \(String(describing: error), privacy: .public)")
            return nil
        }
        guard let data else { return nil }
        guard let owed = try? JSONDecoder().decode(OwedCode.self, from: data) else {
            // Unreadable, such as an older build's format: its age is unknown, so drop it.
            forgetOwedCode()
            return nil
        }
        return owed
    }

    private func forgetOwedCode() {
        owedIsKept = false
        do {
            try secrets.delete(Self.owedCodeKey)
        } catch {
            log.error("couldn't delete the owed code: \(String(describing: error), privacy: .public)")
        }
    }

    // MARK: - Messages

    static func notice(for error: GoogleSignInClientError) -> SignInNotice? {
        switch error {
        case .cancelled: nil
        case .needsSignIn: .sessionEnded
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

/// The Gmail client's token provider (`PillarSync.AccessTokenProvider`). Throws `AccessTokenError.needsSignIn`
/// when there is no session or Google says the grant is gone (the session is ended), and
/// `AccessTokenError.refreshUnavailable` when the session stands but no token can be had now: Google can't be
/// reached, or the SDK holds another account than this session's (after Link picked another; Link with the right
/// one ends that).
extension AuthModel: AccessTokenProvider {
    func accessToken() async throws -> String {
        guard case .configured(let google, _) = setup, isSignedIn, let account else {
            throw AccessTokenError.needsSignIn
        }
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
            throw AccessTokenError.refreshUnavailable
        }
        return token
    }

    /// What a caller is told when its refresh was asked for in a session that has since ended.
    private static func staleAnswer(isSignedIn: Bool) -> AccessTokenError {
        isSignedIn ? .refreshUnavailable : .needsSignIn
    }
}
