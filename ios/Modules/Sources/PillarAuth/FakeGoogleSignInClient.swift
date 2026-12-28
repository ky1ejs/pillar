#if DEBUG
import Foundation

/// Google Sign-In that answers from a script, for unit tests and for UI tests (selected by a launch argument,
/// see `AppEnvironment`). It never reaches Google. Debug builds only.
///
/// Like the SDK, it keeps one session: a sign-in replaces it with the account picked, and `currentAccount` is
/// set by a restore, by a sign-in, and by a token refresh after a restore that couldn't reach Google.
///
/// Like the SDK, it has one slot for the answer it owes. GoogleSignIn 10.1.0's `GIDSignIn` keeps one
/// `_currentOptions`: every sign-in and every restore sets it (`signInWithOptions`), and a flow that finishes
/// answers whichever call set it last. So a sign-in or restore started while another is out takes the slot, and
/// the earlier call never answers. The fake does the same with held calls: a held sign-in, restore, or refresh
/// that restores, is dropped (never answers, counted in `droppedCalls`) when another such call starts. It also
/// counts every call started while another is out (`overlappingCalls`), so tests can show the app makes none.
///
/// Like the SDK, a restore (or a refresh that restores) reads the kept session when it starts and saves it back
/// when it answers, so a `signOut()` while one is held doesn't stop it putting the session back.
@MainActor
public final class FakeGoogleSignInClient: GoogleSignInClient {
    static let serverAuthCode = "fake-server-auth-code"
    static let accessToken = "fake-access-token"
    static let account = GoogleAccount(userID: "fake-user-pat", email: "pat@example.com")
    public static let otherAccount = GoogleAccount(userID: "fake-user-sam", email: "sam@example.com")
    /// What Google grants when every box on the consent page is ticked: sign-in's own scopes and the app's.
    public static let identityScopes = [
        "openid", "https://www.googleapis.com/auth/userinfo.email", "https://www.googleapis.com/auth/userinfo.profile",
    ]
    static let grantedScopes = identityScopes + AuthScopes.requested

    public var restoreResult: Result<Bool, GoogleSignInClientError> = .success(false)
    public var signInResult: Result<GoogleSignInResult, GoogleSignInClientError> =
        .success(GoogleSignInResult(serverAuthCode: serverAuthCode, account: account, grantedScopes: grantedScopes))
    /// The add-scopes sheet's answer. Nil: the user ticks every box, so the kept session gains the scopes asked for.
    var addScopesResult: Result<GoogleSignInResult, GoogleSignInClientError>?
    public var accessTokenResult: Result<String, GoogleSignInClientError> = .success(accessToken)
    /// The account of the session the SDK keeps in its own Keychain entry.
    var keptAccount: GoogleAccount? = account
    /// The scopes the kept session's account granted, as Google reports them.
    public var keptGrantedScopes: [String]? = grantedScopes
    public private(set) var currentAccount: GoogleAccount?
    public var grantedScopes: [String]? { currentAccount == nil ? nil : keptGrantedScopes }
    /// The scopes each add-scopes call asked for.
    private(set) var addedScopeRequests: [[String]] = []

    private(set) var requestedScopes: [[String]] = []
    private(set) var hints: [String?] = []
    /// Calls started while another call was out.
    private(set) var overlappingCalls = 0
    /// Held calls that lost the SDK's one pending answer to a later call, and so never answer.
    private(set) var droppedCalls = 0
    private var callsOut = 0

    private enum Kind { case restore, signIn, accessToken, addScopes }
    /// The held call that holds the SDK's pending answer, if any.
    private var slotHolder: Kind?
    /// Continuations of dropped calls. Kept, never resumed: on the SDK their answer never comes.
    private var dropped: [CheckedContinuation<Void, Never>] = []

    private var holdsNextRestore = false
    private var heldRestore: CheckedContinuation<Void, Never>?
    private var holdsNextSignIn = false
    private var heldSignIn: CheckedContinuation<Void, Never>?
    private var holdsNextAccessToken = false
    private var heldAccessToken: CheckedContinuation<Void, Never>?
    private var holdsNextAddScopes = false
    private var heldAddScopes: CheckedContinuation<Void, Never>?

    /// Makes the next restore wait until `releaseRestore()`. It answers with `restoreResult` as it is then.
    public func holdNextRestore() { holdsNextRestore = true }
    var isHoldingARestore: Bool { heldRestore != nil }
    func releaseRestore() {
        heldRestore?.resume()
        heldRestore = nil
    }

    /// Makes the next sign-in wait, with Google's sheet up, until `releaseSignIn()`. It answers with
    /// `signInResult` as it is then.
    func holdNextSignIn() { holdsNextSignIn = true }
    var isHoldingASignIn: Bool { heldSignIn != nil }
    func releaseSignIn() {
        heldSignIn?.resume()
        heldSignIn = nil
    }

    /// Makes the next token refresh wait until `releaseAccessToken()`. It answers with `accessTokenResult` as it
    /// is then.
    func holdNextAccessToken() { holdsNextAccessToken = true }
    var isHoldingAnAccessToken: Bool { heldAccessToken != nil }
    func releaseAccessToken() {
        heldAccessToken?.resume()
        heldAccessToken = nil
    }
    /// Makes the next add-scopes call wait, with Google's sheet up, until `releaseAddScopes()`. It answers with
    /// `addScopesResult` as it is then.
    func holdNextAddScopes() { holdsNextAddScopes = true }
    var isHoldingAddScopes: Bool { heldAddScopes != nil }
    func releaseAddScopes() {
        heldAddScopes?.resume()
        heldAddScopes = nil
    }

    private(set) var accessTokenRequests = 0
    private(set) var signOutCount = 0
    private(set) var handledURLs: [URL] = []

    public init() {}

    /// Notes a call starting. `takesTheSlot`: it sets the SDK's pending answer (a sign-in or a restore), so a
    /// held call holding it is dropped.
    private func begin(takesTheSlot: Bool) {
        if callsOut > 0 { overlappingCalls += 1 }
        callsOut += 1
        guard takesTheSlot, let holder = slotHolder else { return }
        slotHolder = nil
        droppedCalls += 1
        switch holder {
        case .restore: heldRestore.map { dropped.append($0) }; heldRestore = nil
        case .signIn: heldSignIn.map { dropped.append($0) }; heldSignIn = nil
        case .accessToken: heldAccessToken.map { dropped.append($0) }; heldAccessToken = nil
        case .addScopes: heldAddScopes.map { dropped.append($0) }; heldAddScopes = nil
        }
    }

    /// Waits until released, holding the SDK's pending answer if `kind` takes it. A dropped call never returns.
    private func hold(_ kind: Kind, takesTheSlot: Bool) async {
        if takesTheSlot { slotHolder = kind }
        await withCheckedContinuation { continuation in
            switch kind {
            case .restore: heldRestore = continuation
            case .signIn: heldSignIn = continuation
            case .accessToken: heldAccessToken = continuation
            case .addScopes: heldAddScopes = continuation
            }
        }
        if slotHolder == kind { slotHolder = nil }
    }

    public func restorePreviousSignIn() async throws(GoogleSignInClientError) -> Bool {
        begin(takesTheSlot: true)
        defer { callsOut -= 1 }
        let read = keptAccount
        if holdsNextRestore {
            holdsNextRestore = false
            await hold(.restore, takesTheSlot: true)
        }
        let restored = try restoreResult.get()
        if restored {
            keptAccount = read
            currentAccount = read
        }
        return restored
    }

    public func signIn(scopes: [String], hint: String?) async throws(GoogleSignInClientError) -> GoogleSignInResult {
        begin(takesTheSlot: true)
        defer { callsOut -= 1 }
        requestedScopes.append(scopes)
        hints.append(hint)
        if holdsNextSignIn {
            holdsNextSignIn = false
            await hold(.signIn, takesTheSlot: true)
        }
        let result = try signInResult.get()
        keptAccount = result.account
        keptGrantedScopes = result.grantedScopes
        currentAccount = result.account
        return result
    }

    /// Like the SDK's add-scopes flow, it needs a current user, and it shares the SDK's one pending answer.
    public func addScopes(_ scopes: [String]) async throws(GoogleSignInClientError) -> GoogleSignInResult {
        begin(takesTheSlot: true)
        defer { callsOut -= 1 }
        addedScopeRequests.append(scopes)
        guard let account = currentAccount else { throw .needsSignIn }
        if holdsNextAddScopes {
            holdsNextAddScopes = false
            await hold(.addScopes, takesTheSlot: true)
        }
        let result = try (addScopesResult ?? .success(GoogleSignInResult(
            serverAuthCode: Self.serverAuthCode,
            account: account,
            grantedScopes: Array(Set((keptGrantedScopes ?? []) + scopes)).sorted()
        ))).get()
        if result.account == keptAccount { keptGrantedScopes = result.grantedScopes }
        return result
    }

    public func freshAccessToken() async throws(GoogleSignInClientError) -> String {
        accessTokenRequests += 1
        // With no current user the SDK client restores the session first (`GoogleSDKClient.freshAccessToken`).
        let restores = currentAccount == nil
        begin(takesTheSlot: restores)
        defer { callsOut -= 1 }
        let read = restores ? keptAccount : nil
        if holdsNextAccessToken {
            holdsNextAccessToken = false
            await hold(.accessToken, takesTheSlot: restores)
        }
        let token = try accessTokenResult.get()
        if restores {
            keptAccount = read
            currentAccount = read
        }
        return token
    }

    public func signOut() {
        signOutCount += 1
        keptAccount = nil
        currentAccount = nil
    }

    /// Forgets what a fresh launch of the app wouldn't have in memory: the SDK's current user.
    func simulateRelaunch() {
        currentAccount = nil
    }

    public func handle(_ url: URL) -> Bool {
        handledURLs.append(url)
        return false
    }
}

extension InMemorySecretStore {
    /// Keeps the record an earlier sign-in with `FakeGoogleSignInClient.account` would have left: the service holds
    /// it, or doesn't, for `reason`.
    @MainActor public func keepSession(notLinked reason: String? = nil) {
        let record = KeptSession(
            account: FakeGoogleSignInClient.account, handOff: reason.map { .notLinked($0) } ?? .linked)
        try? write(try JSONEncoder().encode(record), for: AuthModel.sessionKey)
    }
}
#endif
