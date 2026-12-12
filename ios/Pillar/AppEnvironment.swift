import Foundation

/// Builds the app's sign-in from its config, or, in Debug builds, from fakes a launch argument selects.
@MainActor
enum AppEnvironment {
    /// Debug builds only: `--pillar-fake-auth=<mode>` runs sign-in on fakes, never reaching Google or the service.
    /// Modes: `signed-out` (sign-in succeeds), `signed-in` (a session is restored), `sign-in-fails`,
    /// `not-configured`. `--pillar-fake-service=unreachable` makes the fake service unreachable.
    static let fakeAuthArgument = "--pillar-fake-auth="
    static let fakeServiceArgument = "--pillar-fake-service="

    /// - Parameter onSignOut: clears what the app keeps for the account; the local store wires its clear here.
    static func makeAuth(
        arguments: [String],
        info: [String: Any],
        onSignOut: @escaping SignOutHook
    ) -> AuthModel {
        #if DEBUG
        if let mode = value(of: fakeAuthArgument, in: arguments) {
            return makeFakeAuth(mode: mode, service: value(of: fakeServiceArgument, in: arguments), onSignOut: onSignOut)
        }
        #endif
        switch AppConfig.load(from: info) {
        case .failure(let problem):
            return AuthModel(setup: .notConfigured(problem), secrets: InMemorySecretStore(), onSignOut: onSignOut)
        case .success(let config):
            return AuthModel(
                setup: .configured(
                    google: GoogleSDKClient(config: config.google),
                    service: HTTPMailServiceClient(baseURL: config.serviceBaseURL)
                ),
                secrets: KeychainSecretStore(service: KeychainSecretStore.appService),
                onSignOut: onSignOut
            )
        }
    }

    private static func value(of prefix: String, in arguments: [String]) -> String? {
        arguments.last { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }
    }

    #if DEBUG
    private static func makeFakeAuth(mode: String, service: String?, onSignOut: @escaping SignOutHook) -> AuthModel {
        if mode == "not-configured" {
            return AuthModel(
                setup: .notConfigured(.missing(setting: AppConfig.Setting.clientID)),
                secrets: InMemorySecretStore(),
                onSignOut: onSignOut
            )
        }
        let google = FakeGoogleSignInClient()
        switch mode {
        case "signed-in":
            google.restoreResult = .success(true)
        case "sign-in-fails":
            google.signInResult = .failure(.failed(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet))
        default:
            break
        }
        let fakeService = FakeMailServiceClient(answers: service == "unreachable" ? [.unreachable] : [])
        return AuthModel(
            setup: .configured(google: google, service: fakeService),
            secrets: InMemorySecretStore(),
            onSignOut: onSignOut
        )
    }
    #endif
}
