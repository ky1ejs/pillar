import Foundation
import PillarSync
import Testing
@testable import Pillar

/// A hand-moved clock. Scheduled work runs only when a test moves the time past it, in time order.
@MainActor
final class TestScheduler {
    private(set) var now = Date(timeIntervalSince1970: 1_800_000_000)
    private var entries: [(id: Int, at: Date, action: @MainActor @Sendable () async -> Void)] = []
    private var nextID = 0

    var clock: AuthClock {
        AuthClock(now: { self.now }, schedule: { at, action in self.add(at, action) })
    }

    /// Scheduled work not yet run or cancelled.
    var pending: [Date] { entries.map(\.at).sorted() }

    private func add(_ at: Date, _ action: @escaping @MainActor @Sendable () async -> Void) -> ScheduledWork {
        nextID += 1
        let id = nextID
        entries.append((id, at, action))
        return ScheduledWork { [weak self] in self?.entries.removeAll { $0.id == id } }
    }

    /// Moves the time on, running each piece of work as its time comes.
    func advance(by seconds: TimeInterval) async {
        let target = now.addingTimeInterval(seconds)
        while let next = entries.filter({ $0.at <= target }).min(by: { $0.at < $1.at }) {
            entries.removeAll { $0.id == next.id }
            now = max(now, next.at)
            await next.action()
        }
        now = max(now, target)
    }

    /// Moves the time on without running anything, as for an app suspended past its timers.
    func jump(by seconds: TimeInterval) {
        now = now.addingTimeInterval(seconds)
    }

    /// Runs, late, the work that came due while suspended: each runs at the current time, in time order.
    func runOverdue() async {
        while let next = entries.filter({ $0.at <= now }).min(by: { $0.at < $1.at }) {
            entries.removeAll { $0.id == next.id }
            await next.action()
        }
    }
}

@MainActor
struct AuthModelTests {
    let google = FakeGoogleSignInClient()
    let secrets = InMemorySecretStore()
    let time = TestScheduler()

    static let offline = GoogleSignInClientError.unavailable(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)
    static let expired = HandOffState.notLinked(AuthModel.expiredReason)

    func makeModel(
        service: FakeMailServiceClient = FakeMailServiceClient(),
        secrets: (any SecretStore)? = nil,
        onSignOut: @escaping SignOutHook = {}
    ) -> AuthModel {
        AuthModel(
            setup: .configured(google: google, service: service),
            secrets: secrets ?? self.secrets,
            clock: time.clock,
            onSignOut: onSignOut
        )
    }

    func owed(in store: (any SecretStore)? = nil) throws -> OwedCode? {
        try (store ?? secrets).read(AuthModel.owedCodeKey).map { try JSONDecoder().decode(OwedCode.self, from: $0) }
    }

    func kept(in store: (any SecretStore)? = nil) throws -> KeptSession? {
        try (store ?? secrets).read(AuthModel.sessionKey).map { try JSONDecoder().decode(KeptSession.self, from: $0) }
    }

    func keepOwed(_ code: String, issuedSecondsAgo age: TimeInterval) throws {
        let owed = OwedCode(code: code, issuedAt: time.now.addingTimeInterval(-age))
        try secrets.write(try JSONEncoder().encode(owed), for: AuthModel.owedCodeKey)
    }

    func expectNotLinked(_ model: AuthModel, containing text: String? = nil) {
        guard case .notLinked(let reason) = model.handOff else {
            Issue.record("expected the service not linked, got \(model.handOff)")
            return
        }
        if let text { #expect(reason.contains(text), "reason: \(reason)") }
    }

    /// Lets other tasks run until `condition` holds.
    func waitUntil(_ condition: () async -> Bool) async {
        for _ in 0..<1000 {
            if await condition() { return }
            await Task.yield()
        }
        Issue.record("condition never held")
    }

    /// A signed-in model whose sign-in is still posting, held by the service.
    func signInWithHeldPost(_ service: FakeMailServiceClient) async -> (AuthModel, Task<Void, Never>) {
        await service.holdNextPost()
        let model = makeModel(service: service)
        await model.start()
        let signIn = Task { await model.signIn() }
        await waitUntil { await service.isHoldingAPost }
        return (model, signIn)
    }

    // MARK: - Scopes

    @Test func requestsExactlyGmailModify() {
        // NFR-11: the service refuses a grant with any wider scope. Sign-in's own (openid, email, profile) come
        // from the SDK, not from this list.
        #expect(AuthScopes.requested == ["https://www.googleapis.com/auth/gmail.modify"])
    }

    @Test func signInAsksForTheRequestedScopes() async {
        let model = makeModel()
        await model.start()
        await model.signIn()
        #expect(google.requestedScopes == [["https://www.googleapis.com/auth/gmail.modify"]])
    }

    // MARK: - none → linked / owed / not linked

    @Test func signInPostsTheServerCodeAndForgetsIt() async throws {
        let service = FakeMailServiceClient()
        let model = makeModel(service: service)
        await model.start()
        await model.signIn()

        #expect(model.state == .signedIn)
        #expect(model.handOff == .delivered)
        #expect(await service.postedCodes == [FakeGoogleSignInClient.serverAuthCode])
        #expect(try owed() == nil)
        #expect(time.pending.isEmpty)
    }

    @Test func unreachableServiceStillSignsInAndOwesTheCodeUntilItsDeadline() async throws {
        let model = makeModel(service: FakeMailServiceClient(answers: [.unreachable]))
        await model.start()
        await model.signIn()

        #expect(model.state == .signedIn)
        #expect(model.handOff == .owed)
        #expect(try owed() == OwedCode(code: FakeGoogleSignInClient.serverAuthCode, issuedAt: time.now))
        // The first retry, and the deadline 10 minutes after the code was issued.
        #expect(time.pending == [time.now.addingTimeInterval(5), time.now.addingTimeInterval(600)])
        #expect(model.hasScheduledRetry)
    }

    @Test func missingServerCodeLeavesTheServiceNotLinked() async {
        google.signInResult = .success(GoogleSignInResult(serverAuthCode: nil))
        let service = FakeMailServiceClient()
        let model = makeModel(service: service)
        await model.start()
        await model.signIn()

        #expect(model.state == .signedIn)
        expectNotLinked(model)
        #expect(await service.postedCodes.isEmpty)
    }

    @Test func codeTheKeychainCouldNotKeepIsPostedOnceOnly() async {
        let service = FakeMailServiceClient(answers: [.unreachable])
        let model = makeModel(service: service, secrets: FailingSecretStore())
        await model.start()
        await model.signIn()

        #expect(model.state == .signedIn)
        expectNotLinked(model, containing: "couldn't be kept")
        #expect(time.pending.isEmpty)
        #expect(await service.postedCodes.count == 1)
    }

    @Test func codeTheKeychainCouldNotKeepStillLinksOnSuccess() async {
        let model = makeModel(secrets: FailingSecretStore())
        await model.start()
        await model.signIn()
        #expect(model.handOff == .delivered)
    }

    // MARK: - owed → linked / owed / not linked

    @Test func retryLinksOnceTheServiceIsBack() async throws {
        let service = FakeMailServiceClient(answers: [.unreachable, .unreachable, nil])
        let model = makeModel(service: service)
        await model.start()
        await model.signIn()

        await time.advance(by: 5) // second post fails
        #expect(model.handOff == .owed)
        await time.advance(by: 15) // third succeeds

        #expect(model.handOff == .delivered)
        #expect(await service.postedCodes.count == 3)
        #expect(try owed() == nil)
        #expect(try kept()?.handOff == .linked)
        #expect(time.pending.isEmpty)
    }

    @Test func serviceDownForTheWholeTenMinutesEndsNotLinked() async throws {
        // The app stays in the foreground the whole time and the network never changes.
        let service = FakeMailServiceClient(answers: [.unreachable])
        let model = makeModel(service: service)
        await model.start()
        await model.signIn()

        await time.advance(by: 599)
        #expect(model.handOff == .owed)
        #expect(try owed() != nil)

        await time.advance(by: 1)

        #expect(model.handOff == Self.expired)
        #expect(try owed() == nil)
        #expect(try kept()?.handOff == .notLinked(AuthModel.expiredReason))
        #expect(time.pending.isEmpty)
        // At sign-in, then after 5, 20, 50, 110, 230 and 470 seconds; none at or after the deadline.
        #expect(await service.postedCodes.count == 7)
        #expect(model.state == .signedIn) // mail still works (FR-38)

        // Settings offers Link, which gets a fresh code interactively.
        google.signInResult = .success(GoogleSignInResult(serverAuthCode: "fresh-code", account: FakeGoogleSignInClient.account))
        await model.linkService()
        #expect(google.requestedScopes.count == 2)
        #expect(await service.postedCodes.last == "fresh-code")
    }

    @Test func retryThatSleptThroughTheDeadlineSendsNothing() async throws {
        let service = FakeMailServiceClient(answers: [.unreachable])
        let model = makeModel(service: service)
        await model.start()
        await model.signIn()
        await time.advance(by: 230) // posts at 5, 20, 50, 110 and 230 s; the next is due at 470 s

        // Suspended from 230 s to 700 s: the retry due at 470 s and the deadline both wake late.
        time.jump(by: 470)
        await time.runOverdue()

        #expect(await service.postedCodes.count == 6)
        #expect(model.handOff == Self.expired)
        #expect(try owed() == nil)
        #expect(try kept()?.handOff == .notLinked(AuthModel.expiredReason))
        #expect(time.pending.isEmpty)
    }

    @Test func handOffReadsExpiredOnceTheDeadlinePassesBeforeAnythingRuns() async throws {
        let model = makeModel(service: FakeMailServiceClient(answers: [.unreachable]))
        await model.start()
        await model.signIn()

        time.jump(by: 600)

        // Nothing has run yet, but what Settings draws is already right.
        #expect(model.handOff == Self.expired)
    }

    @Test func foregroundAfterTheDeadlineDropsTheCodeWithoutPosting() async throws {
        let service = FakeMailServiceClient(answers: [.unreachable])
        let model = makeModel(service: service)
        await model.start()
        await model.signIn()
        time.jump(by: 601) // suspended past both the retries and the deadline

        await model.resume()

        #expect(model.handOff == Self.expired)
        #expect(try owed() == nil)
        #expect(try kept()?.handOff == .notLinked(AuthModel.expiredReason))
        #expect(await service.postedCodes.count == 1)
        #expect(time.pending.isEmpty)
    }

    @Test func foregroundBeforeTheDeadlinePostsAgain() async throws {
        let service = FakeMailServiceClient(answers: [.unreachable, nil])
        let model = makeModel(service: service)
        await model.start()
        await model.signIn()
        time.jump(by: 3)

        await model.resume()

        #expect(model.handOff == .delivered)
        #expect(await service.postedCodes.count == 2)
        #expect(time.pending.isEmpty)
    }

    @Test func inFlightPostThatSucceedsAfterTheDeadlineLinks() async throws {
        let service = FakeMailServiceClient()
        let (model, signIn) = await signInWithHeldPost(service)

        await time.advance(by: 600)
        #expect(model.handOff == Self.expired)
        #expect(try owed() == nil)

        await service.release(answering: nil)
        await signIn.value

        #expect(model.handOff == .delivered)
        #expect(try kept()?.handOff == .linked)
        #expect(time.pending.isEmpty)
    }

    @Test func inFlightPostThatFailsAfterTheDeadlineStaysNotLinked() async throws {
        let service = FakeMailServiceClient()
        let (model, signIn) = await signInWithHeldPost(service)

        await time.advance(by: 600)
        await service.release(answering: .unreachable)
        await signIn.value

        #expect(model.handOff == Self.expired)
        #expect(time.pending.isEmpty) // no retry after the deadline
        #expect(await service.postedCodes.count == 1)
        #expect(try owed() == nil)
        #expect(try kept()?.handOff == .notLinked(AuthModel.expiredReason))
    }

    @Test func inFlightPostRefusedAfterTheDeadlineStaysNotLinked() async throws {
        let service = FakeMailServiceClient()
        let (model, signIn) = await signInWithHeldPost(service)

        await time.advance(by: 600)
        await service.release(answering: .refused(status: 400, reason: "code_rejected"))
        await signIn.value

        expectNotLinked(model)
        #expect(time.pending.isEmpty)
    }

    @Test func refusedCodeIsForgottenAndTheServiceIsNotLinked() async throws {
        let model = makeModel(service: FakeMailServiceClient(answers: [.refused(status: 400, reason: "code_rejected")]))
        await model.start()
        await model.signIn()

        #expect(model.state == .signedIn)
        expectNotLinked(model, containing: "code_rejected")
        #expect(try owed() == nil)
        #expect(time.pending.isEmpty)
    }

    @Test func serviceWithSignInOffKeepsTheCodeOwed() async throws {
        let service = FakeMailServiceClient(answers: [.refused(status: 503, reason: "not_configured")])
        let model = makeModel(service: service)
        await model.start()
        await model.signIn()

        #expect(model.handOff == .owed)
        #expect(try owed() != nil)
        #expect(model.hasScheduledRetry)
    }

    // MARK: - A replayed code (409)

    @Test func replayAfterATimedOutPostCountsAsReceivedWhenTheServiceIsSignedIn() async throws {
        // The first post timed out after the service had started the exchange; the retry gets 409.
        let service = FakeMailServiceClient(
            answers: [.unreachable, .refused(status: 409, reason: "code_already_used")],
            status: .success(ServiceAuthStatus(configured: true, signedIn: true))
        )
        let model = makeModel(service: service)
        await model.start()
        await model.signIn()
        await time.advance(by: 5)

        #expect(model.handOff == .delivered)
        #expect(await service.statusRequests == 1)
        #expect(try owed() == nil)
        #expect(try kept()?.handOff == .linked)
        #expect(time.pending.isEmpty)
    }

    @Test func replayWhenTheServiceIsSignedOutIsNotLinked() async throws {
        let service = FakeMailServiceClient(
            answers: [.refused(status: 409, reason: "code_already_used")],
            status: .success(ServiceAuthStatus(configured: true, signedIn: false))
        )
        let model = makeModel(service: service)
        await model.start()
        await model.signIn()

        expectNotLinked(model, containing: "already seen")
        #expect(try owed() == nil)
        #expect(time.pending.isEmpty)
    }

    @Test func replayWithUnreadableStatusIsNotLinked() async {
        let service = FakeMailServiceClient(
            answers: [.refused(status: 409, reason: "code_already_used")],
            status: .failure(.unreachable)
        )
        let model = makeModel(service: service)
        await model.start()
        await model.signIn()

        expectNotLinked(model, containing: "status")
    }

    // MARK: - Launch

    @Test func owedCodeIsPostedAgainAtTheNextLaunch() async throws {
        try keepOwed(FakeGoogleSignInClient.serverAuthCode, issuedSecondsAgo: 120)
        google.restoreResult = .success(true)
        let service = FakeMailServiceClient()
        let model = makeModel(service: service)
        await model.start()

        #expect(model.handOff == .delivered)
        #expect(await service.postedCodes == [FakeGoogleSignInClient.serverAuthCode])
        #expect(try owed() == nil)
    }

    @Test func owedCodeAtLaunchKeepsItsOriginalDeadline() async throws {
        try keepOwed("owed-code", issuedSecondsAgo: 120)
        google.restoreResult = .success(true)
        let model = makeModel(service: FakeMailServiceClient(answers: [.unreachable]))
        await model.start()

        #expect(model.handOff == .owed)
        #expect(time.pending.last == time.now.addingTimeInterval(480))
        await time.advance(by: 480)
        #expect(model.handOff == Self.expired)
        #expect(try owed() == nil)
    }

    @Test func launchAfterTheDeadlineDropsTheCodeWithoutPosting() async throws {
        try keepOwed("old-code", issuedSecondsAgo: AuthModel.owedCodeMaxAge + 1)
        google.restoreResult = .success(true)
        let service = FakeMailServiceClient()
        let model = makeModel(service: service)
        await model.start()

        #expect(await service.postedCodes.isEmpty)
        #expect(try owed() == nil)
        #expect(model.handOff == Self.expired)
        #expect(model.state == .signedIn) // mail still works (FR-38)
    }

    @Test func codeIssuedInTheFutureIsDropped() async throws {
        // The device clock moved back since the code was kept: its real age is unknown.
        try keepOwed("future-code", issuedSecondsAgo: -3600)
        google.restoreResult = .success(true)
        let service = FakeMailServiceClient()
        let model = makeModel(service: service)
        await model.start()

        #expect(await service.postedCodes.isEmpty)
        #expect(try owed() == nil)
        #expect(model.handOff == Self.expired)
    }

    @Test func unreadableKeptCodeIsDropped() async throws {
        try secrets.write(Data("plain-old-code".utf8), for: AuthModel.owedCodeKey)
        google.restoreResult = .success(true)
        let service = FakeMailServiceClient()
        let model = makeModel(service: service)
        await model.start()

        #expect(await service.postedCodes.isEmpty)
        #expect(try secrets.read(AuthModel.owedCodeKey) == nil)
        #expect(model.handOff == .notLinked(AuthModel.unknownReason))
    }

    @Test func owedCodeIsDroppedAtLaunchWithoutASession() async throws {
        try keepOwed("owed-code", issuedSecondsAgo: 30)
        let service = FakeMailServiceClient()
        let model = makeModel(service: service)
        await model.start()

        #expect(model.state == .signedOut(nil))
        #expect(await service.postedCodes.isEmpty)
        #expect(try owed() == nil)
    }

    /// A second model on the same Keychain, as after the app is killed and launched again.
    func relaunch(service: FakeMailServiceClient = FakeMailServiceClient()) async -> AuthModel {
        google.simulateRelaunch()
        google.restoreResult = .success(true)
        let model = makeModel(service: service)
        await model.start()
        return model
    }

    @Test func relaunchAfterTheCodeExpiredStillShowsNotLinkedAndOffersLink() async throws {
        let first = makeModel(service: FakeMailServiceClient(answers: [.unreachable]))
        await first.start()
        await first.signIn()
        await time.advance(by: 600)
        #expect(first.handOff == Self.expired)

        let service = FakeMailServiceClient()
        let second = await relaunch(service: service)

        #expect(second.handOff == Self.expired)
        google.signInResult = .success(GoogleSignInResult(serverAuthCode: "fresh-code", account: FakeGoogleSignInClient.account))
        await second.linkService()
        #expect(google.requestedScopes.count == 2)
        #expect(await service.postedCodes == ["fresh-code"])
        #expect(second.handOff == .delivered)
    }

    @Test func relaunchAfterLinkingStillShowsLinked() async throws {
        let first = makeModel()
        await first.start()
        await first.signIn()
        #expect(try kept() == KeptSession(account: FakeGoogleSignInClient.account, handOff: .linked))

        let service = FakeMailServiceClient()
        let second = await relaunch(service: service)

        #expect(second.handOff == .delivered)
        #expect(await service.postedCodes.isEmpty)
    }

    @Test func relaunchAfterARefusalKeepsItsReason() async throws {
        let first = makeModel(service: FakeMailServiceClient(answers: [.refused(status: 400, reason: "code_rejected")]))
        await first.start()
        await first.signIn()

        let second = await relaunch()

        expectNotLinked(second, containing: "code_rejected")
        #expect(try kept()?.handOff == .notLinked(AuthModel.handOffMessage(for: .refused(status: 400, reason: "code_rejected"))))
    }

    @Test func relaunchAfterAReplayTheServiceDeniedIsNotLinked() async throws {
        let first = makeModel(service: FakeMailServiceClient(
            answers: [.refused(status: 409, reason: "code_already_used")],
            status: .success(ServiceAuthStatus(configured: true, signedIn: false))
        ))
        await first.start()
        await first.signIn()

        let second = await relaunch()

        expectNotLinked(second, containing: "already seen")
    }

    @Test func relaunchAfterSignInGaveNoCodeIsNotLinked() async throws {
        google.signInResult = .success(GoogleSignInResult(serverAuthCode: nil, account: FakeGoogleSignInClient.account))
        let first = makeModel()
        await first.start()
        await first.signIn()

        let second = await relaunch()

        expectNotLinked(second, containing: "no code")
    }

    @Test func relaunchWhileOwedBeforeTheDeadlinePostsAgainAndKeepsTheDeadline() async throws {
        let first = makeModel(service: FakeMailServiceClient(answers: [.unreachable]))
        await first.start()
        await first.signIn()
        #expect(try kept()?.handOff == .pending)
        time.jump(by: 100) // killed after 100 s; its timers die with it

        let service = FakeMailServiceClient(answers: [.unreachable])
        let second = await relaunch(service: service)

        #expect(second.handOff == .owed)
        #expect(await service.postedCodes == [FakeGoogleSignInClient.serverAuthCode])
        #expect(time.pending.contains(time.now.addingTimeInterval(500)))
    }

    @Test func relaunchAfterTheAppWasKilledPastTheDeadlineIsNotLinked() async throws {
        let first = makeModel(service: FakeMailServiceClient(answers: [.unreachable]))
        await first.start()
        await first.signIn()
        time.jump(by: 3600) // killed while owed; no timer ever ran

        let service = FakeMailServiceClient()
        let second = await relaunch(service: service)

        #expect(second.handOff == Self.expired)
        #expect(await service.postedCodes.isEmpty)
        #expect(try owed() == nil)
        #expect(try kept()?.handOff == .notLinked(AuthModel.expiredReason))
    }

    @Test func relaunchWithTheCodeLostIsNotLinked() async throws {
        // The Keychain kept the record but not the code; the app was killed before the one post answered.
        try secrets.write(
            try JSONEncoder().encode(KeptSession(account: FakeGoogleSignInClient.account, handOff: .pending)),
            for: AuthModel.sessionKey
        )
        let service = FakeMailServiceClient()
        let model = await relaunch(service: service)

        #expect(model.handOff == .notLinked(AuthModel.lostReason))
        #expect(await service.postedCodes.isEmpty)
        #expect(try kept()?.handOff == .notLinked(AuthModel.lostReason))
    }

    @Test func relaunchOfflineKeepsTheHandOffState() async throws {
        let first = makeModel()
        await first.start()
        await first.signIn()

        google.simulateRelaunch()
        google.restoreResult = .failure(Self.offline)
        let second = makeModel()
        await second.start()

        #expect(second.state == .signedInCantRefresh)
        #expect(second.handOff == .delivered)
    }

    @Test func relaunchAfterSignOutHasNothingKept() async throws {
        let first = makeModel(service: FakeMailServiceClient(answers: [.unreachable]))
        await first.start()
        await first.signIn()
        await first.signOut()

        google.simulateRelaunch()
        google.restoreResult = .success(false)
        let second = makeModel()
        await second.start()

        #expect(second.state == .signedOut(nil))
        #expect(second.handOff == .idle)
        #expect(try owed() == nil)
        #expect(try kept() == nil)
    }

    @Test func launchWithoutASessionDropsAStaleRecord() async throws {
        try secrets.write(
            try JSONEncoder().encode(KeptSession(account: FakeGoogleSignInClient.account, handOff: .linked)),
            for: AuthModel.sessionKey
        )
        let model = makeModel()
        await model.start()

        #expect(model.state == .signedOut(nil))
        #expect(try kept() == nil)
    }

    @Test func unreadableSessionRecordIsDropped() async throws {
        try secrets.write(Data("not json".utf8), for: AuthModel.sessionKey)
        let model = await relaunch()

        #expect(model.handOff == .notLinked(AuthModel.unknownReason))
        #expect(try kept()?.handOff == .notLinked(AuthModel.unknownReason))
    }

    @Test func foregroundAndNetworkReturnDoNothingWhenSignedOut() async throws {
        let service = FakeMailServiceClient()
        let model = makeModel(service: service)
        await model.start()

        await model.resume()

        #expect(model.state == .signedOut(nil))
        #expect(google.accessTokenRequests == 0)
        #expect(await service.postedCodes.isEmpty)
        #expect(try kept() == nil)
    }

    @Test func foregroundAndNetworkReturnChangeNothingOnceLinkedOrNotLinked() async throws {
        for answers: [MailServiceError?] in [[nil], [.refused(status: 400, reason: "code_rejected")]] {
            let service = FakeMailServiceClient(answers: answers)
            let model = makeModel(service: service)
            await model.start()
            await model.signIn()
            let before = model.handOff
            let keptBefore = try kept()

            await model.resume()

            #expect(model.handOff == before)
            #expect(try kept() == keptBefore)
            #expect(await service.postedCodes.count == 1)
            await model.signOut()
        }
    }

    @Test func owedCodeMaxAgeIsTenMinutes() {
        #expect(AuthModel.owedCodeMaxAge == 600)
        #expect(AuthModel.retryDelays.reduce(0, +) < 600)
    }

    // MARK: - not linked → Link

    @Test func linkServiceGetsAFreshCodeInteractively() async throws {
        let service = FakeMailServiceClient(answers: [.refused(status: 400, reason: "code_rejected"), nil])
        let model = makeModel(service: service)
        await model.start()
        await model.signIn()
        expectNotLinked(model)

        await model.linkService()

        #expect(google.requestedScopes.count == 2)
        #expect(model.handOff == .delivered)
        #expect(model.state == .signedIn)
        #expect(await service.postedCodes.count == 2)
    }

    @Test func linkWhileAnExpiredPostIsInFlightIgnoresTheOldAnswer() async throws {
        let service = FakeMailServiceClient()
        let (model, signIn) = await signInWithHeldPost(service)
        await time.advance(by: 600)
        google.signInResult = .success(GoogleSignInResult(serverAuthCode: "fresh-code", account: FakeGoogleSignInClient.account))

        await model.linkService()
        #expect(model.handOff == .delivered)

        await service.release(answering: .refused(status: 400, reason: "code_rejected"))
        await signIn.value
        #expect(model.handOff == .delivered)
    }

    @Test func cancelledLinkLeavesTheServiceNotLinked() async throws {
        let model = makeModel(service: FakeMailServiceClient(answers: [.refused(status: 400, reason: "code_rejected")]))
        await model.start()
        await model.signIn()
        google.signInResult = .failure(.cancelled)

        let keptBefore = try kept()
        await model.linkService()

        expectNotLinked(model, containing: "code_rejected")
        #expect(model.state == .signedIn)
        #expect(try kept() == keptBefore)
    }

    @Test func linkHintsTheSignedInAccount() async {
        let model = makeModel(service: FakeMailServiceClient(answers: [.refused(status: 400, reason: "code_rejected"), nil]))
        await model.start()
        await model.signIn()
        await model.linkService()

        // The first sign-in has no account to hint; Link offers the session's.
        #expect(google.hints == [nil, FakeGoogleSignInClient.account.email])
        #expect(model.handOff == .delivered)
    }

    @Test func linkHintsTheKeptAccountAfterARelaunch() async {
        let first = makeModel(service: FakeMailServiceClient(answers: [.unreachable]))
        await first.start()
        await first.signIn()
        await time.advance(by: 600)

        let second = await relaunch()
        await second.linkService()

        #expect(google.hints.last == FakeGoogleSignInClient.account.email)
        #expect(second.handOff == .delivered)
    }

    @Test func linkWithADifferentAccountIsRefusedAndLeavesTheSessionAlone() async throws {
        var hookCalls = 0
        let service = FakeMailServiceClient(answers: [.refused(status: 400, reason: "code_rejected")])
        let model = makeModel(service: service, onSignOut: { hookCalls += 1 })
        await model.start()
        await model.signIn()
        google.signInResult = .success(GoogleSignInResult(serverAuthCode: "other-code", account: FakeGoogleSignInClient.otherAccount))

        await model.linkService()

        expectNotLinked(model, containing: "different Google account (sam@example.com)")
        expectNotLinked(model, containing: "pick pat@example.com")
        #expect(await service.postedCodes == [FakeGoogleSignInClient.serverAuthCode]) // not "other-code"
        #expect(model.state == .signedIn)
        #expect(hookCalls == 0)
        #expect(google.signOutCount == 0)
        #expect(try kept()?.account == FakeGoogleSignInClient.account)
        #expect(try owed() == nil)
        // The SDK keeps one session and now holds the other account: no token of it goes out.
        await #expect(throws: AccessTokenError.refreshUnavailable) { try await model.accessToken() }
        #expect(model.state == .signedIn)
    }

    @Test func linkWithTheRightAccountAfterARefusedOneLinksAndTokensFlowAgain() async throws {
        let service = FakeMailServiceClient(answers: [.refused(status: 400, reason: "code_rejected"), nil])
        let model = makeModel(service: service)
        await model.start()
        await model.signIn()
        google.signInResult = .success(GoogleSignInResult(serverAuthCode: "other-code", account: FakeGoogleSignInClient.otherAccount))
        await model.linkService()

        google.signInResult = .success(GoogleSignInResult(serverAuthCode: "fresh-code", account: FakeGoogleSignInClient.account))
        await model.linkService()

        #expect(model.handOff == .delivered)
        #expect(await service.postedCodes == [FakeGoogleSignInClient.serverAuthCode, "fresh-code"])
        #expect(try await model.accessToken() == FakeGoogleSignInClient.accessToken)
    }

    @Test func relaunchAfterARefusedAccountKeepsTheRefusalAndWithholdsTokens() async throws {
        let first = makeModel(service: FakeMailServiceClient(answers: [.refused(status: 400, reason: "code_rejected")]))
        await first.start()
        await first.signIn()
        google.signInResult = .success(GoogleSignInResult(serverAuthCode: "other-code", account: FakeGoogleSignInClient.otherAccount))
        await first.linkService()

        let second = await relaunch() // the SDK restores the other account's session

        expectNotLinked(second, containing: "different Google account")
        #expect(second.state == .signedIn)
        await #expect(throws: AccessTokenError.refreshUnavailable) { try await second.accessToken() }
    }

    @Test func refusedAccountDropsAnExpiredOwedCode() async throws {
        let service = FakeMailServiceClient(answers: [.unreachable])
        let model = makeModel(service: service)
        await model.start()
        await model.signIn()
        time.jump(by: 600) // reads expired; the deadline timer hasn't run
        google.signInResult = .success(GoogleSignInResult(serverAuthCode: "other-code", account: FakeGoogleSignInClient.otherAccount))

        await model.linkService()

        expectNotLinked(model, containing: "different Google account")
        #expect(try owed() == nil)
        #expect(time.pending.isEmpty)
    }

    @Test func failedLinkIsNotLinkedWithItsMessageAcrossARelaunch() async throws {
        let model = makeModel(service: FakeMailServiceClient(answers: [.refused(status: 400, reason: "code_rejected")]))
        await model.start()
        await model.signIn()
        google.signInResult = .failure(Self.offline)

        await model.linkService()
        expectNotLinked(model, containing: "Couldn't reach Google")

        let second = await relaunch()
        expectNotLinked(second, containing: "Couldn't reach Google")
    }

    @Test func accessTokenAdoptsTheAccountWhenTheRecordHasNone() async throws {
        try secrets.write(try JSONEncoder().encode(KeptSession(account: nil, handOff: .linked)), for: AuthModel.sessionKey)
        google.simulateRelaunch()
        google.restoreResult = .failure(Self.offline) // the SDK has no current user yet
        let model = makeModel()
        await model.start()

        #expect(try await model.accessToken() == FakeGoogleSignInClient.accessToken)
        #expect(try kept() == KeptSession(account: FakeGoogleSignInClient.account, handOff: .linked))
    }

    @Test func linkServiceDoesNothingWhileLinkedOrOwed() async {
        let model = makeModel(service: FakeMailServiceClient(answers: [nil, .unreachable]))
        await model.start()
        await model.signIn()
        await model.linkService()
        #expect(google.requestedScopes.count == 1)
    }

    // MARK: - Sign-in errors

    @Test func cancelledSignInReturnsToSignedOutQuietly() async {
        google.signInResult = .failure(.cancelled)
        let service = FakeMailServiceClient()
        let model = makeModel(service: service)
        await model.start()
        await model.signIn()

        #expect(model.state == .signedOut(nil))
        #expect(await service.postedCodes.isEmpty)
    }

    @Test func offlineSignInShowsAnError() async {
        google.signInResult = .failure(Self.offline)
        let model = makeModel()
        await model.start()
        await model.signIn()

        guard case .signedOut(.failed(let message)) = model.state else {
            Issue.record("expected the error state, got \(model.state)")
            return
        }
        #expect(message.contains("Couldn't reach Google"))
    }

    @Test func otherSignInFailureShowsAnError() async {
        google.signInResult = .failure(.failed(domain: "com.google.GIDSignIn", code: -1))
        let model = makeModel()
        await model.start()
        await model.signIn()
        guard case .signedOut(.failed(let message)) = model.state else {
            Issue.record("expected the error state, got \(model.state)")
            return
        }
        #expect(message.contains("didn't finish"))
    }

    // MARK: - Keychain, never UserDefaults (NFR-10)

    @Test func owedCodeGoesToTheKeychainNotUserDefaults() async throws {
        let keychain = KeychainSecretStore(service: "dev.kylejs.pillar.tests.\(UUID().uuidString)")
        defer {
            try? keychain.delete(AuthModel.owedCodeKey)
            try? keychain.delete(AuthModel.sessionKey)
        }
        let model = makeModel(service: FakeMailServiceClient(answers: [.unreachable]), secrets: keychain)
        await model.start()
        await model.signIn()

        #expect(try owed(in: keychain)?.code == FakeGoogleSignInClient.serverAuthCode)
        let defaults = UserDefaults.standard.dictionaryRepresentation()
        let leaked = defaults.filter { "\($0.value)".contains(FakeGoogleSignInClient.serverAuthCode) }
        #expect(leaked.isEmpty)

        let record = try #require(try kept(in: keychain))
        #expect(record.handOff == .pending)
        let recordLeaked = defaults.filter { "\($0.value)".contains(FakeGoogleSignInClient.account.userID) }
        #expect(recordLeaked.isEmpty)

        await time.advance(by: 600)
        #expect(try owed(in: keychain) == nil)
        #expect(try kept(in: keychain)?.handOff == .notLinked(AuthModel.expiredReason))
        await model.signOut()
        #expect(try kept(in: keychain) == nil)
    }

    // MARK: - Restoring the session

    @Test func notConfiguredSaysSoAndIgnoresSignIn() async {
        let problem = ConfigProblem.missing(setting: AppConfig.Setting.clientID)
        let model = AuthModel(setup: .notConfigured(problem), secrets: secrets, clock: time.clock, onSignOut: {})
        await model.start()
        await model.signIn()
        #expect(model.state == .notConfigured(problem))
    }

    @Test func restoredSessionIsSignedIn() async {
        google.restoreResult = .success(true)
        let model = makeModel()
        await model.start()
        #expect(model.state == .signedIn)
        // No record of a hand-off: Settings offers Link rather than claiming nothing is wrong.
        #expect(model.handOff == .notLinked(AuthModel.unknownReason))
    }

    @Test func noPreviousSessionIsSignedOut() async {
        var hookCalls = 0
        let model = makeModel(onSignOut: { hookCalls += 1 })
        await model.start()
        #expect(model.state == .signedOut(nil))
        #expect(!model.isSignedIn)
        #expect(hookCalls == 0)
    }

    @Test func offlineLaunchStaysSignedInThenRecovers() async throws {
        // Restore fails for lack of network: the session stands, and the main view shows.
        google.restoreResult = .failure(Self.offline)
        google.accessTokenResult = .failure(Self.offline)
        let model = makeModel()
        await model.start()
        #expect(model.state == .signedInCantRefresh)
        #expect(model.isSignedIn)

        // Still offline: the token provider says so, without asking for a sign-in.
        await #expect(throws: AccessTokenError.refreshUnavailable) { try await model.accessToken() }
        #expect(model.state == .signedInCantRefresh)

        // The network returns: resume() refreshes and the session is whole again.
        google.accessTokenResult = .success(FakeGoogleSignInClient.accessToken)
        await model.resume()
        #expect(model.state == .signedIn)
        #expect(try await model.accessToken() == FakeGoogleSignInClient.accessToken)
    }

    @Test func unknownRestoreErrorKeepsTheSession() async {
        // Only an error that says the grant is gone signs out.
        google.restoreResult = .failure(.failed(domain: "com.google.GIDSignIn", code: -1))
        let model = makeModel()
        await model.start()
        #expect(model.state == .signedInCantRefresh)
    }

    // MARK: - Access tokens

    @Test func accessTokenComesFromTheSDK() async throws {
        google.restoreResult = .success(true)
        let model = makeModel()
        await model.start()
        #expect(try await model.accessToken() == FakeGoogleSignInClient.accessToken)
        #expect(google.accessTokenRequests == 1)
    }

    @Test func accessTokenNeedsSignInWhenSignedOut() async {
        let model = makeModel()
        await model.start()
        await #expect(throws: AccessTokenError.needsSignIn) { try await model.accessToken() }
        #expect(google.accessTokenRequests == 0)
    }

    @Test func offlineRefreshKeepsTheSession() async {
        google.restoreResult = .success(true)
        google.accessTokenResult = .failure(Self.offline)
        let model = makeModel()
        await model.start()
        await #expect(throws: AccessTokenError.refreshUnavailable) { try await model.accessToken() }
        #expect(model.state == .signedInCantRefresh)
        #expect(model.isSignedIn)
    }

    @Test func modelIsAnAccessTokenProvider() async throws {
        google.restoreResult = .success(true)
        let model = makeModel()
        await model.start()
        // The Gmail client's own protocol, from PillarSync: sign-in supplies it, with no second protocol.
        let provider: any PillarSync.AccessTokenProvider = model
        #expect(try await provider.accessToken() == FakeGoogleSignInClient.accessToken)
    }

    @Test func gmailClientTakesTheModelAsItsTokenProvider() async {
        // Signed out: the Gmail client stops at the token, before any request (the base URL is never reached).
        let model = makeModel()
        await model.start()
        let gmail = GmailClient(tokens: model, baseURL: URL(string: "https://gmail.invalid/")!)
        await #expect(throws: GmailError.needsSignIn) { try await gmail.profile() }
        #expect(google.accessTokenRequests == 0)
    }

    // MARK: - Sign-out, and a grant that is gone (any → none)

    @Test func signOutForgetsEverythingAndCallsTheHook() async throws {
        var hookCalls = 0
        let model = makeModel(service: FakeMailServiceClient(answers: [.unreachable]), onSignOut: { hookCalls += 1 })
        await model.start()
        await model.signIn()
        #expect(try owed() != nil)
        #expect(!time.pending.isEmpty)

        await model.signOut()

        #expect(hookCalls == 1)
        #expect(google.signOutCount == 1)
        #expect(model.state == .signedOut(nil))
        #expect(model.handOff == .idle)
        #expect(time.pending.isEmpty)
        #expect(try owed() == nil)
        #expect(try kept() == nil)
    }

    @Test func signOutWhileAPostIsInFlightIgnoresItsAnswer() async throws {
        let service = FakeMailServiceClient()
        let (model, signIn) = await signInWithHeldPost(service)

        await model.signOut()
        await service.release(answering: nil)
        await signIn.value

        #expect(model.handOff == .idle)
        #expect(model.state == .signedOut(nil))
        #expect(try kept() == nil)
    }

    @Test func revokedGrantOnRefreshRunsSignOutOnce() async throws {
        var hookCalls = 0
        google.restoreResult = .success(true)
        google.accessTokenResult = .failure(.needsSignIn)
        try keepOwed("owed-code", issuedSecondsAgo: 30)
        let model = makeModel(service: FakeMailServiceClient(answers: [.unreachable]), onSignOut: { hookCalls += 1 })
        await model.start()
        #expect(model.handOff == .owed)

        await #expect(throws: AccessTokenError.needsSignIn) { try await model.accessToken() }
        await #expect(throws: AccessTokenError.needsSignIn) { try await model.accessToken() }

        #expect(model.state == .signedOut(.sessionEnded))
        #expect(hookCalls == 1)
        #expect(google.signOutCount == 1)
        #expect(model.handOff == .idle)
        #expect(try owed() == nil)
        #expect(try kept() == nil)
        #expect(time.pending.isEmpty)
    }

    @Test func revokedGrantAtLaunchRunsSignOutOnce() async throws {
        var hookCalls = 0
        google.restoreResult = .failure(.needsSignIn)
        try keepOwed("owed-code", issuedSecondsAgo: 30)
        let service = FakeMailServiceClient()
        let model = makeModel(service: service, onSignOut: { hookCalls += 1 })
        await model.start()

        #expect(model.state == .signedOut(.sessionEnded))
        #expect(hookCalls == 1)
        #expect(google.signOutCount == 1)
        #expect(try owed() == nil)
        #expect(try kept() == nil)
        #expect(await service.postedCodes.isEmpty)
        await #expect(throws: AccessTokenError.needsSignIn) { try await model.accessToken() }
        #expect(hookCalls == 1)
    }

    @Test func revokedGrantAfterAnOfflineLaunchRunsSignOutOnce() async throws {
        var hookCalls = 0
        google.restoreResult = .failure(Self.offline)
        google.accessTokenResult = .failure(.needsSignIn)
        let model = makeModel(onSignOut: { hookCalls += 1 })
        await model.start()
        #expect(model.state == .signedInCantRefresh)

        await model.resume()

        #expect(model.state == .signedOut(.sessionEnded))
        #expect(hookCalls == 1)
        #expect(google.signOutCount == 1)
        #expect(try kept() == nil)
    }

    @Test func urlsGoToTheSDK() {
        let model = makeModel()
        let url = URL(string: "com.googleusercontent.apps.example:/oauth2redirect")!
        model.handle(url)
        #expect(google.handledURLs == [url])
    }
}

/// A secret store whose writes fail, as a locked Keychain's would.
struct FailingSecretStore: SecretStore {
    func read(_ key: String) throws -> Data? { nil }
    func write(_ data: Data, for key: String) throws { throw KeychainError(status: errSecInteractionNotAllowed) }
    func delete(_ key: String) throws {}
}
