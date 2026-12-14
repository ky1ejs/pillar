import Foundation
import PillarSync
import Testing
@testable import Pillar

/// PILLAR-97 criterion 3: the app reads the scopes Google reports granted, gives no token without the Gmail scope
/// (so no sync calls Gmail only to be refused), and asks Google for it again through GoogleSignIn's add-scopes flow.
@MainActor
struct GmailAccessTests {
    let google = FakeGoogleSignInClient()
    let secrets = InMemorySecretStore()
    let time = TestScheduler()

    func makeModel(service: FakeMailServiceClient = FakeMailServiceClient()) -> AuthModel {
        AuthModel(
            setup: .configured(google: google, service: service),
            secrets: secrets, clock: time.clock, onSignOut: {})
    }

    /// The code the add-scopes sheet returns, told apart from sign-in's.
    static let addScopesCode = "fake-add-scopes-code"

    /// The add-scopes sheet with every box ticked, returning a new code.
    func grantOnTheSheet() {
        google.addScopesResult = .success(GoogleSignInResult(
            serverAuthCode: Self.addScopesCode, account: FakeGoogleSignInClient.account,
            grantedScopes: FakeGoogleSignInClient.grantedScopes))
    }

    /// The consent page's Gmail box left unticked: sign-in succeeds without the scope.
    func signInWithoutGmail(_ model: AuthModel) async {
        google.signInResult = .success(GoogleSignInResult(
            serverAuthCode: FakeGoogleSignInClient.serverAuthCode, account: FakeGoogleSignInClient.account,
            grantedScopes: FakeGoogleSignInClient.identityScopes))
        await model.start()
        await model.signIn()
    }

    /// A session the SDK keeps, with the record an earlier sign-in left, restoring at `start()`.
    func keepSession(grantedScopes: [String]?) throws {
        let record = KeptSession(account: FakeGoogleSignInClient.account, handOff: .linked)
        try secrets.write(try JSONEncoder().encode(record), for: AuthModel.sessionKey)
        google.restoreResult = .success(true)
        google.keptGrantedScopes = grantedScopes
    }

    /// GoogleSignIn answers an add-scopes call for scopes already granted with this error, which the SDK client
    /// reads as the session standing as it is (`GoogleSDKClient.addScopes`).
    @Test func theSDKsAlreadyGrantedCodeIsTheOneTheClientReads() {
        #expect(GoogleErrorClassifier.scopesAlreadyGrantedCode == -8)
    }

    @Test func theAppAsksForGmailModifyAndNothingWider() async {
        #expect(AuthScopes.requested == ["https://www.googleapis.com/auth/gmail.modify"])
        let model = makeModel()
        await model.start()
        await model.signIn()
        #expect(google.requestedScopes == [AuthScopes.requested])
        #expect(model.grantedScopes == FakeGoogleSignInClient.grantedScopes)
        #expect(!model.lacksGmailAccess)
    }

    @Test func aSignInWithoutTheGmailScopeGivesNoTokenAndAsksAgainOnRequest() async throws {
        let model = makeModel()
        await signInWithoutGmail(model)
        #expect(model.state == .signedIn)
        #expect(model.lacksGmailAccess)
        // No token goes out, so the Gmail client stops before any request.
        let gmail = GmailClient(tokens: model, baseURL: URL(string: "https://gmail.invalid/")!)
        await #expect(throws: AccessTokenError.missingGmailAccess) { try await gmail.profile() }

        #expect(await model.requestGmailAccess())
        #expect(google.addedScopeRequests == [AuthScopes.requested])
        #expect(!model.lacksGmailAccess)
        #expect(try await model.accessToken() == FakeGoogleSignInClient.accessToken)
    }

    /// The unticked box: the service refuses sign-in's code for lacking `gmail.modify`, so it isn't linked. The
    /// add-scopes sheet's code goes to it the way sign-in's does, so one sheet leaves the app syncing and linked.
    @Test func theSheetsCodeLinksAServiceThatRefusedSignInsForScope() async throws {
        let service = FakeMailServiceClient(answers: [.refused(status: 403, reason: "scope_refused"), nil])
        let model = makeModel(service: service)
        await signInWithoutGmail(model)
        guard case .notLinked = model.handOff else {
            Issue.record("sign-in's scope-less code should leave the service not linked, not \(model.handOff)")
            return
        }

        grantOnTheSheet()
        #expect(await model.requestGmailAccess())
        #expect(await service.postedCodes == [FakeGoogleSignInClient.serverAuthCode, Self.addScopesCode])
        #expect(model.handOff == .delivered)
        #expect(try await model.accessToken() == FakeGoogleSignInClient.accessToken)
    }

    /// A service that holds the sign-in already is left as it is: the sheet's code isn't posted.
    @Test func theSheetsCodeIsntPostedToALinkedService() async throws {
        let service = FakeMailServiceClient()
        try keepSession(grantedScopes: FakeGoogleSignInClient.identityScopes)
        let model = makeModel(service: service)
        await model.start()
        #expect(model.handOff == .delivered)

        grantOnTheSheet()
        #expect(await model.requestGmailAccess())
        #expect(await service.postedCodes.isEmpty)
        #expect(model.handOff == .delivered)
    }

    /// A sheet that still leaves Gmail out posts nothing: the service would only refuse the code again.
    @Test func aSheetThatLeavesGmailOutPostsNoCode() async {
        let service = FakeMailServiceClient(answers: [.refused(status: 403, reason: "scope_refused")])
        let model = makeModel(service: service)
        await signInWithoutGmail(model)
        google.addScopesResult = .success(GoogleSignInResult(
            serverAuthCode: Self.addScopesCode, account: FakeGoogleSignInClient.account,
            grantedScopes: FakeGoogleSignInClient.identityScopes))
        #expect(await !model.requestGmailAccess())
        #expect(await service.postedCodes == [FakeGoogleSignInClient.serverAuthCode])
    }

    @Test func aRestoredSessionWithoutTheGmailScopeGivesNoToken() async throws {
        try keepSession(grantedScopes: FakeGoogleSignInClient.identityScopes)
        let model = makeModel()
        await model.start()
        #expect(model.state == .signedIn)
        #expect(model.lacksGmailAccess)
        await #expect(throws: AccessTokenError.missingGmailAccess) { try await model.accessToken() }
    }

    @Test func aRefreshThatReportsTheScopeGoneStopsTheToken() async throws {
        try keepSession(grantedScopes: FakeGoogleSignInClient.grantedScopes)
        let model = makeModel()
        await model.start()
        #expect(try await model.accessToken() == FakeGoogleSignInClient.accessToken)
        // Google's answer to a later refresh no longer lists the Gmail scope (revoked in the account's settings).
        google.keptGrantedScopes = FakeGoogleSignInClient.identityScopes
        await #expect(throws: AccessTokenError.missingGmailAccess) { try await model.accessToken() }
        #expect(model.lacksGmailAccess)
    }

    @Test func scopesGoogleDoesntReportDontStopTheToken() async throws {
        try keepSession(grantedScopes: nil)
        let model = makeModel()
        await model.start()
        #expect(model.grantedScopes == nil)
        #expect(!model.lacksGmailAccess)
        #expect(try await model.accessToken() == FakeGoogleSignInClient.accessToken)
    }

    @Test func aCancelledOrFailedRequestLeavesTheScopeMissing() async throws {
        let model = makeModel()
        await signInWithoutGmail(model)
        google.addScopesResult = .failure(.cancelled)
        #expect(await !model.requestGmailAccess())
        #expect(model.lacksGmailAccess)
        #expect(model.state == .signedIn)

        google.addScopesResult = .failure(.failed(domain: "com.google.GIDSignIn", code: -1))
        #expect(await !model.requestGmailAccess())
        #expect(model.lacksGmailAccess)
        #expect(model.isSignedIn)

        // The user ticks the box but leaves Gmail out again: still missing.
        google.addScopesResult = .success(GoogleSignInResult(
            account: FakeGoogleSignInClient.account, grantedScopes: FakeGoogleSignInClient.identityScopes))
        #expect(await !model.requestGmailAccess())
        #expect(model.lacksGmailAccess)
    }

    @Test func aGrantGoneDuringTheRequestEndsTheSession() async {
        let model = makeModel()
        await signInWithoutGmail(model)
        google.addScopesResult = .failure(.needsSignIn)
        #expect(await !model.requestGmailAccess())
        #expect(model.state == .signedOut(.sessionEnded))
        #expect(model.grantedScopes == nil)
    }

    @Test func whileTheSheetIsUpNoOtherCallWaitsBehindIt() async throws {
        let model = makeModel()
        await signInWithoutGmail(model)
        google.holdNextAddScopes()
        let request = Task { await model.requestGmailAccess() }
        while !google.isHoldingAddScopes { await Task.yield() }
        #expect(model.isRequestingAccess)

        // A token, a second request, Link and sign-in answer at once rather than queue behind Google's sheet.
        await #expect(throws: AccessTokenError.refreshUnavailable) { try await model.accessToken() }
        #expect(await !model.requestGmailAccess())
        await model.linkService()
        #expect(google.overlappingCalls == 0)

        google.releaseAddScopes()
        #expect(await request.value)
        #expect(!model.isRequestingAccess)
        #expect(try await model.accessToken() == FakeGoogleSignInClient.accessToken)
    }

    @Test func aSignOutWhileTheSheetIsUpDropsItsAnswer() async {
        let model = makeModel()
        await signInWithoutGmail(model)
        google.holdNextAddScopes()
        let request = Task { await model.requestGmailAccess() }
        while !google.isHoldingAddScopes { await Task.yield() }

        await model.signOut()
        google.releaseAddScopes()
        #expect(await !request.value)
        #expect(model.grantedScopes == nil)
        #expect(model.state == .signedOut(nil))
    }
}
