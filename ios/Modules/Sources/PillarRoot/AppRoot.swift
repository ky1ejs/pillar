import MailFeature
import PillarAuth
#if DEBUG
import PillarSync
#endif

/// What an app runs on: the sign-in, the mail that takes its tokens from it, and the sign-out that erases the mail. Each
/// app target builds one at launch, so no target can sign out and leave the mail behind.
@MainActor
public struct AppRoot {
    public let session: AppSession
    public let mail: MailModel
    #if DEBUG
    private let arguments: [String]
    private let makeAuth: @MainActor (_ arguments: [String]) -> AuthModel
    private let signOut: SignOutRelay
    #endif

    /// - Parameters:
    ///   - arguments: the launch arguments, which in Debug builds choose the fakes (`AppEnvironment`).
    ///   - info: the app's Info.plist, with its sign-in settings (`AppConfig`).
    ///   - platform: what the app target passes in.
    ///   - endsAtSignOut: builds what the app target runs on the session and the mail, and returns what ends it. A
    ///     sign-out calls that first, before it erases the mail. An app with nothing to end returns `{}`.
    public init(
        arguments: [String], info: [String: Any], environment: [String: String], platform: AppPlatform,
        endsAtSignOut: (AppSession, MailModel) -> @MainActor () -> Void
    ) {
        // Sign-out erases the store. The hook runs only after launch, by when the mail model is set.
        let signOut = SignOutRelay()
        let makeAuth = { @MainActor (arguments: [String]) in
            AppEnvironment.makeAuth(
                arguments: arguments,
                info: info,
                environment: environment,
                platform: platform,
                // The UI tests' scenario switch (`AppSession.replace`) waits for this to finish, so keep it
                // finishing: a clear that never returns would stop every switch.
                onSignOut: { try await signOut.signedOut() }
            )
        }
        session = AppSession(auth: makeAuth(arguments))
        // The session hands on the current sign-in's tokens, so a UI test's scenario switch reaches the mail too.
        mail = AppEnvironment.makeMail(
            arguments: arguments, info: info, environment: environment, platform: platform, session: session)
        signOut.mail = mail
        signOut.endPlatform = endsAtSignOut(session, mail)
        #if DEBUG
        self.arguments = arguments
        self.makeAuth = makeAuth
        self.signOut = signOut
        #endif
    }

    #if DEBUG
    /// Lets UI tests switch the fakes in the running app, when this launch's arguments ask for it (`UITestScenarios`);
    /// nil otherwise. `commands` are the app target's own notifications, by name.
    public func uiTestScenarios(commands: [String: @MainActor () async -> Void]) -> UITestScenarios? {
        let (session, mail, makeAuth, signOut) = (session, mail, makeAuth, signOut)
        return UITestScenarios.listen(arguments: arguments, commands: commands) { arguments in
            // As a launch on the scenario's arguments: its fake Gmail, and the store emptied unless it is kept.
            await session.replace(
                with: makeAuth(arguments),
                beforeSignOut: { signOut.isSwitching = true },
                beforeSwap: {
                    signOut.isSwitching = false
                    FakeGmailServer.serve(AppEnvironment.fakeGmailMode(in: arguments))
                    await mail.startOver(keepingStore: arguments.contains(AppEnvironment.keepStoreArgument))
                }
            )
        }
    }
    #endif
}

/// Lets the sign-out hook, made before the mail model, reach it.
@MainActor
private final class SignOutRelay {
    var mail: MailModel?
    var endPlatform: (@MainActor () -> Void)?
    #if DEBUG
    /// Set while a UI test's scenario switch signs the old sign-in out. The switch then empties or keeps the store
    /// itself (`MailModel.startOver`), as the scenario asks.
    var isSwitching = false
    #endif

    /// The sign-out hook: ends what the app target runs, such as the push registration, and erases the account's mail.
    func signedOut() async throws {
        endPlatform?()
        #if DEBUG
        if !isSwitching { try await mail?.eraseAll() }
        #else
        try await mail?.eraseAll()
        #endif
    }
}
