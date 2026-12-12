import Foundation
import Observation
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
    /// Nothing to hand off: signed out, or signed in with no hand-off this launch.
    case idle
    /// Owed, with a post in flight.
    case sending
    /// The service holds the sign-in.
    case delivered
    /// The service couldn't be reached. The code is in the Keychain and is posted again, with backoff and on
    /// foreground, until the service takes it or its deadline (`AuthModel.owedCodeMaxAge`) passes.
    case owed
    /// The service doesn't hold this sign-in: it refused the code, or the code expired before it could be
    /// delivered. Mail still works (FR-38); `linkService()` gets a fresh code. The message says why.
    case notLinked(String)
}

/// Thrown by `AccessTokenProvider.accessToken()`.
enum AuthError: Error, Equatable {
    /// No session, or Google says the grant is gone. Only a sign-in helps.
    case needsSignIn
    /// Google can't be reached right now. The session stands; try again later.
    case cannotRefreshNow
}

/// Gives the Gmail client an access token, refreshed when needed.
protocol AccessTokenProvider: Sendable {
    /// A current access token. Throws `AuthError.needsSignIn` when there is no session or Google refused it, and
    /// `AuthError.cannotRefreshNow` when Google can't be reached; the session stands then.
    func accessToken() async throws -> String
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

/// Sign-in, the hand-off of the server auth code to the mail service, sign-out and the access token.
///
/// ## The hand-off
///
/// The server auth code is a credential that lives 10 minutes. Its record (`HandOffRecord`) moves like this:
///
/// | From          | Event                                                    | To                                     |
/// |---------------|----------------------------------------------------------|----------------------------------------|
/// | none          | sign-in or Link returns a code, kept in the Keychain     | owed: post now, deadline scheduled     |
/// | none          | sign-in or Link returns a code the Keychain can't keep   | owed for this one post only            |
/// | none          | sign-in or Link returns no code                          | not linked                             |
/// | owed          | post succeeds (even after the deadline)                  | linked; Keychain entry deleted         |
/// | owed          | post refused (400, 403, 413, 415, a 502 with a reason)   | not linked; Keychain entry deleted     |
/// | owed          | 409 `code_already_used`, then status says signed in     | linked; Keychain entry deleted         |
/// | owed          | 409, then status signed out or unreadable                | not linked; Keychain entry deleted     |
/// | owed          | no answer, 429, 503 or a bare 5xx, before the deadline   | owed; next retry only if before it     |
/// | owed          | the same, at or after the deadline, or code not kept     | not linked (expired); entry deleted    |
/// | owed          | deadline: timer, foreground, network return or launch    | not linked (expired); entry deleted, retries cancelled |
/// | not linked    | a post already in flight at the deadline succeeds        | linked                                 |
/// | not linked    | a post already in flight at the deadline fails           | not linked (unchanged)                 |
/// | not linked    | Link: a new code                                         | as from none, under a new generation   |
/// | any           | sign-out, or Google says the grant is gone               | none; entry deleted, work cancelled    |
///
/// Each new code starts a new generation; timers and in-flight posts of an older one change nothing. Settings
/// derives what it shows from the record and the clock (`handOff`), so an owed code past its deadline reads as
/// not linked even in the instant before the deadline timer runs.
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
    /// How long an owed code is kept. Google's authorization codes live 10 minutes ("Token types", Google Cloud
    /// authentication docs: authorization codes, lifetime 10 minutes, single use), so after that the service
    /// could only be refused, and the code is dropped.
    nonisolated static let owedCodeMaxAge: TimeInterval = 10 * 60
    /// Waits before each retry of an owed code, counted from the failure before. A retry that would land at or
    /// after the deadline isn't scheduled; the deadline timer ends the hand-off instead.
    static let retryDelays: [TimeInterval] = [5, 15, 30, 60, 120, 240]
    static let expiredReason = "The mail service couldn't be reached before the sign-in code expired."

    private enum HandOffRecord: Equatable {
        case none
        case owed(OwedCode)
        case linked
        case notLinked(String)
    }

    private var record: HandOffRecord = .none
    private var inFlight = false

    @ObservationIgnored private let setup: AuthSetup
    @ObservationIgnored private let secrets: any SecretStore
    @ObservationIgnored private let onSignOut: SignOutHook
    @ObservationIgnored private let clock: AuthClock
    @ObservationIgnored private var started = false
    /// Bumped by each new code and by sign-out; work of an older generation does nothing.
    @ObservationIgnored private var generation = 0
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
        do throws(GoogleSignInClientError) {
            state = try await google.restorePreviousSignIn() ? .signedIn : .signedOut(nil)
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
            await reconcileOwedCode()
        } else {
            forgetOwedCode()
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
        case .signedOut, .starting: break
        case .signingIn, .signedIn, .signedInCantRefresh, .notConfigured: return
        }
        state = .signingIn
        let result: GoogleSignInResult
        do throws(GoogleSignInClientError) {
            result = try await google.signIn(scopes: AuthScopes.requested)
        } catch .cancelled {
            state = .signedOut(nil)
            return
        } catch {
            state = .signedOut(Self.notice(for: error))
            return
        }
        state = .signedIn
        await handOffNewCode(result.serverAuthCode)
    }

    /// Gets a fresh server auth code for a service that doesn't hold the sign-in. The SDK only mints one in an
    /// interactive sign-in, so this shows Google's sheet again; the app's own session is unaffected.
    func linkService() async {
        guard case .configured(let google, _) = setup, isSignedIn else { return }
        guard case .notLinked = handOff else { return }
        let result: GoogleSignInResult
        do throws(GoogleSignInClientError) {
            result = try await google.signIn(scopes: AuthScopes.requested)
        } catch .cancelled {
            return
        } catch {
            if case .failed(let message) = Self.notice(for: error) { setNotLinked(message) }
            return
        }
        guard isSignedIn else { return }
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
        cancelHandOffWork()
        google.signOut()
        forgetOwedCode()
        record = .none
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
        record = .owed(owed)
        scheduleDeadline(for: owed)
        await post(owed)
    }

    /// At launch, on foreground and on network return: drops an owed code past its deadline, otherwise posts it
    /// (unless a post is already in flight) and makes sure its deadline is scheduled.
    private func reconcileOwedCode() async {
        if case .owed(let owed) = record {
            guard clock.now() < owed.deadline else { return expire() }
            if deadlineWork == nil { scheduleDeadline(for: owed) }
            guard !inFlight else { return }
            await post(owed)
            return
        }
        // Nothing owed in memory: look in the Keychain, as at launch.
        guard record == .none, let owed = loadOwedCode() else { return }
        generation += 1
        owedIsKept = true
        failedPosts = 0
        // A code issued in the future means the clock moved back since: its real age is unknown, so drop it.
        guard clock.now() < owed.deadline, owed.issuedAt <= clock.now() else {
            record = .owed(owed)
            return expire()
        }
        record = .owed(owed)
        scheduleDeadline(for: owed)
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

        switch answer {
        case nil:
            // The service has the grant, whatever the clock says now.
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

    /// Ends an owed hand-off at its deadline. A post still in flight may yet link it.
    private func expire() {
        forgetOwedCode()
        cancelHandOffWork()
        setNotLinked(Self.expiredReason)
        log.notice("owed server auth code expired; dropped")
    }

    private func link() {
        forgetOwedCode()
        cancelHandOffWork()
        record = .linked
    }

    private func setNotLinked(_ reason: String) {
        record = .notLinked(reason)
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

extension AuthModel: AccessTokenProvider {
    func accessToken() async throws -> String {
        guard case .configured(let google, _) = setup, isSignedIn else { throw AuthError.needsSignIn }
        do throws(GoogleSignInClientError) {
            let token = try await google.freshAccessToken()
            if state == .signedInCantRefresh { state = .signedIn }
            return token
        } catch .needsSignIn {
            await endSession(.sessionEnded)
            throw AuthError.needsSignIn
        } catch {
            if state == .signedIn { state = .signedInCantRefresh }
            throw AuthError.cannotRefreshNow
        }
    }
}
