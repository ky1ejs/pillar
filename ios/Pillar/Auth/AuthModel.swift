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

/// Where handing the server auth code to the mail service stands.
enum HandOffState: Equatable, Sendable {
    case idle
    case sending
    case delivered
    /// The service couldn't be reached. The code is in the Keychain and is posted again, with backoff and on
    /// foreground, until the service takes it or it is older than `AuthModel.owedCodeMaxAge`.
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

/// The time and the waits between retries, so tests can run them instantly.
struct AuthClock: Sendable {
    var now: @Sendable () -> Date
    var sleep: @Sendable (Duration) async throws -> Void

    static let system = AuthClock(now: { Date() }, sleep: { try await Task.sleep(for: $0) })
}

/// A server auth code the service hasn't taken yet, as kept in the Keychain.
struct OwedCode: Codable, Equatable, Sendable {
    var code: String
    /// When Google issued it, near enough: when sign-in returned it.
    var issuedAt: Date
}

/// Sign-in, the hand-off of the server auth code to the mail service, sign-out and the access token.
@MainActor
@Observable
final class AuthModel {
    private(set) var state: AuthState = .starting
    private(set) var handOff: HandOffState = .idle

    /// The Keychain key of the server auth code the service hasn't taken yet.
    static let owedCodeKey = "owed-server-auth-code"
    /// How long an owed code is kept. Google's authorization codes live 10 minutes ("Token types", Google Cloud
    /// authentication docs: authorization codes, lifetime 10 minutes, single use), so after that the service
    /// could only be refused, and the code is dropped.
    static let owedCodeMaxAge: TimeInterval = 10 * 60
    /// Waits between posts of an owed code while the app runs: 7 minutes 50 seconds in all, inside the code's
    /// lifetime. Foregrounding the app posts it too.
    static let retryDelays: [Duration] = [.seconds(5), .seconds(15), .seconds(30), .seconds(60), .seconds(120), .seconds(240)]

    @ObservationIgnored private let setup: AuthSetup
    @ObservationIgnored private let secrets: any SecretStore
    @ObservationIgnored private let onSignOut: SignOutHook
    @ObservationIgnored private let clock: AuthClock
    @ObservationIgnored private var started = false
    /// The running retry loop, if any. Internal so tests can wait for it.
    @ObservationIgnored private(set) var retryTask: Task<Void, Never>?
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

    /// Restores the last session, then posts a code still owed to the service. Runs once per launch.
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
            state = .signedOut(.sessionEnded)
        } catch .cancelled {
            state = .signedOut(nil)
        } catch {
            // A session is kept and Google hasn't said it is gone: stay signed in and retry later.
            log.notice("couldn't restore the session now: \(String(describing: error), privacy: .public)")
            state = .signedInCantRefresh
        }
        // The code is the service's to exchange whatever became of the app's own session.
        await resumeHandOff()
    }

    /// Tries again what is waiting on the network: refreshing the session, and an owed code. The app calls it on
    /// foreground and when the network comes back.
    func resume() async {
        guard started, state != .starting else { return }
        if state == .signedInCantRefresh {
            _ = try? await accessToken()
        }
        await resumeHandOff()
    }

    /// Runs Google's sign-in, then hands the server auth code to the service. Sign-in completes even when the
    /// service can't be reached (FR-38): the code is kept in the Keychain and posted again.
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
            if case .failed(let message) = Self.notice(for: error) { handOff = .notLinked(message) }
            return
        }
        state = .signedIn
        await handOffNewCode(result.serverAuthCode)
    }

    /// Forgets the session and anything owed to the service, then clears the app's data through the hook.
    func signOut() async {
        guard case .configured(let google, _) = setup else { return }
        retryTask?.cancel()
        retryTask = nil
        google.signOut()
        forgetOwedCode()
        handOff = .idle
        state = .signedOut(nil)
        await onSignOut()
    }

    /// Passes on Google's redirect back into the app.
    @discardableResult
    func handle(_ url: URL) -> Bool {
        guard case .configured(let google, _) = setup else { return false }
        return google.handle(url)
    }

    // MARK: - Hand-off

    private func handOffNewCode(_ code: String?) async {
        guard let code, !code.isEmpty else {
            log.error("sign-in returned no server auth code")
            handOff = .notLinked("Google gave no code for the mail service.")
            return
        }
        let owed = OwedCode(code: code, issuedAt: clock.now())
        var kept = true
        do {
            try secrets.write(try JSONEncoder().encode(owed), for: Self.owedCodeKey)
        } catch {
            log.error("couldn't keep the server auth code in the Keychain: \(String(describing: error), privacy: .public)")
            kept = false
        }
        await deliver(owed, kept: kept)
    }

    /// Posts the owed code, if one is kept and young enough; drops it if it is too old.
    private func resumeHandOff() async {
        guard handOff != .sending, let owed = owedCode() else { return }
        guard !isExpired(owed) else {
            dropExpired()
            return
        }
        await deliver(owed, kept: true)
    }

    private func deliver(_ owed: OwedCode, kept: Bool) async {
        guard case .configured(_, let service) = setup else { return }
        handOff = .sending
        do throws(MailServiceError) {
            try await service.postAuthCode(owed.code)
            forgetOwedCode()
            handOff = .delivered
            log.info("mail service took the server auth code")
        } catch where error.isReplay {
            // Seen within the hour: taken after a post that timed out, or refused. Ask the service which.
            forgetOwedCode()
            await confirmWithStatus()
        } catch where error.isRetryable && kept {
            handOff = .owed
            log.notice("mail service unreachable; the server auth code is owed")
            startRetrying()
        } catch {
            forgetOwedCode()
            handOff = .notLinked(Self.handOffMessage(for: error))
            log.error("mail service refused the server auth code: \(String(describing: error), privacy: .public)")
        }
    }

    /// After a replayed code, the service holds the sign-in only if its status says it is signed in.
    private func confirmWithStatus() async {
        guard case .configured(_, let service) = setup else { return }
        do throws(MailServiceError) {
            let status = try await service.authStatus()
            handOff = status.signedIn
                ? .delivered
                : .notLinked("The mail service had already seen this code and isn't signed in.")
        } catch {
            handOff = .notLinked("The mail service had already seen this code, and its status couldn't be read.")
        }
    }

    /// Posts the owed code again after each of `retryDelays`, while it is owed and young enough.
    private func startRetrying() {
        guard retryTask == nil else { return }
        retryTask = Task { [weak self] in
            for delay in Self.retryDelays {
                guard let clock = self?.clock else { return }
                do { try await clock.sleep(delay) } catch { return }
                guard let self, self.handOff == .owed else { break }
                await self.resumeHandOff()
                guard self.handOff == .owed else { break }
            }
            self?.retryTask = nil
        }
    }

    private func isExpired(_ owed: OwedCode) -> Bool {
        clock.now().timeIntervalSince(owed.issuedAt) > Self.owedCodeMaxAge
    }

    private func dropExpired() {
        forgetOwedCode()
        handOff = .notLinked("The mail service couldn't be reached before the sign-in code expired.")
        log.notice("owed server auth code expired; dropped")
    }

    private func owedCode() -> OwedCode? {
        do {
            return try secrets.read(Self.owedCodeKey).flatMap { try? JSONDecoder().decode(OwedCode.self, from: $0) }
        } catch {
            log.error("couldn't read the owed code: \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    private func forgetOwedCode() {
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
            if isSignedIn { state = .signedOut(.sessionEnded) }
            throw AuthError.needsSignIn
        } catch {
            if state == .signedIn { state = .signedInCantRefresh }
            throw AuthError.cannotRefreshNow
        }
    }
}
