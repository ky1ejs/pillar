import Foundation
import Observation
import os

/// Where sign-in stands.
enum AuthState: Equatable, Sendable {
    /// Restoring the last session at launch.
    case starting
    /// The build has no usable Google client IDs or service URL, so sign-in can't start.
    case notConfigured(ConfigProblem)
    case signedOut(SignInNotice?)
    case signingIn
    case signedIn
}

/// What the sign-in screen says above its button.
enum SignInNotice: Equatable, Sendable {
    /// The last sign-in failed; the message says why.
    case failed(String)
    /// The kept session couldn't be restored or refreshed: Google refused it.
    case sessionEnded
}

/// Where handing the server auth code to the mail service stands.
enum HandOffState: Equatable, Sendable {
    case idle
    case sending
    case delivered
    /// The service couldn't be reached. The code is in the Keychain and is posted again at the next launch.
    case owed
    /// The service refused the code, or it couldn't be kept for a retry. Signing in again gets a new one.
    case failed(String)
}

/// Thrown by `AccessTokenProvider.accessToken()` when there is no usable session.
enum AuthError: Error, Equatable {
    case needsSignIn
}

/// Gives the Gmail client an access token, refreshed when needed.
protocol AccessTokenProvider: Sendable {
    /// A current access token. Throws `AuthError.needsSignIn` when there is no session or Google refused it;
    /// other errors (no network) leave the session as it is.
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

/// Sign-in, the hand-off of the server auth code to the mail service, sign-out and the access token.
@MainActor
@Observable
final class AuthModel {
    private(set) var state: AuthState = .starting
    private(set) var handOff: HandOffState = .idle

    /// The Keychain key of a server auth code the service hasn't taken yet.
    static let owedCodeKey = "owed-server-auth-code"

    @ObservationIgnored private let setup: AuthSetup
    @ObservationIgnored private let secrets: any SecretStore
    @ObservationIgnored private let onSignOut: SignOutHook
    @ObservationIgnored private var started = false
    @ObservationIgnored private let log = Logger(subsystem: "dev.kylejs.pillar", category: "auth")

    init(setup: AuthSetup, secrets: any SecretStore, onSignOut: @escaping SignOutHook) {
        self.setup = setup
        self.secrets = secrets
        self.onSignOut = onSignOut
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
        } catch {
            state = .signedOut(Self.notice(for: error))
        }
        // The code is the service's to exchange whatever became of the app's own session.
        if let code = owedCode() {
            await deliver(code, kept: true)
        }
    }

    /// Runs Google's sign-in, then hands the server auth code to the service. Sign-in completes even when the
    /// service can't be reached (FR-38): the code is kept in the Keychain and posted at the next launch.
    func signIn() async {
        guard case .configured(let google, _) = setup else { return }
        switch state {
        case .signedOut, .starting: break
        case .signingIn, .signedIn, .notConfigured: return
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

        guard let code = result.serverAuthCode, !code.isEmpty else {
            log.error("sign-in returned no server auth code")
            handOff = .failed("Google gave no code for the mail service. Sign out and sign in again.")
            return
        }
        var kept = true
        do {
            try secrets.write(Data(code.utf8), for: Self.owedCodeKey)
        } catch {
            log.error("couldn't keep the server auth code in the Keychain: \(String(describing: error), privacy: .public)")
            kept = false
        }
        await deliver(code, kept: kept)
    }

    /// Forgets the session and anything owed to the service, then clears the app's data through the hook.
    func signOut() async {
        guard case .configured(let google, _) = setup else { return }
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

    private func deliver(_ code: String, kept: Bool) async {
        guard case .configured(_, let service) = setup else { return }
        handOff = .sending
        do throws(MailServiceError) {
            try await service.postAuthCode(code)
            forgetOwedCode()
            handOff = .delivered
            log.info("mail service took the server auth code")
        } catch where error.isRetryable && kept {
            handOff = .owed
            log.notice("mail service unreachable; the server auth code is owed")
        } catch {
            forgetOwedCode()
            handOff = .failed(Self.handOffMessage(for: error))
            log.error("mail service refused the server auth code: \(String(describing: error), privacy: .public)")
        }
    }

    private func owedCode() -> String? {
        do {
            return try secrets.read(Self.owedCodeKey).flatMap { String(data: $0, encoding: .utf8) }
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
        case .failed(let domain, let code) where domain == NSURLErrorDomain:
            .failed("Couldn't reach Google (\(code)). Check the connection and try again.")
        case .failed(let domain, let code):
            .failed("Sign-in didn't finish (\(domain) \(code)). Try again.")
        }
    }

    static func handOffMessage(for error: MailServiceError) -> String {
        switch error {
        case .unreachable:
            "The mail service couldn't be reached, and the code couldn't be kept to try again. Sign out and sign in again."
        case .refused(let status, let reason):
            "The mail service refused this sign-in (\(reason ?? String(status))). Sign out and sign in again."
        }
    }
}

extension AuthModel: AccessTokenProvider {
    func accessToken() async throws -> String {
        guard case .configured(let google, _) = setup, state == .signedIn else { throw AuthError.needsSignIn }
        do throws(GoogleSignInClientError) {
            return try await google.freshAccessToken()
        } catch .needsSignIn {
            if state == .signedIn { state = .signedOut(.sessionEnded) }
            throw AuthError.needsSignIn
        }
    }
}
