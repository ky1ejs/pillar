import Foundation
import GRDB
import PillarStore
import PillarSync
import Synchronization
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
        isProtectedDataAvailable: @escaping @MainActor () -> Bool = { true },
        onSignOut: @escaping SignOutHook = {}
    ) -> AuthModel {
        AuthModel(
            setup: .configured(google: google, service: service),
            secrets: secrets ?? self.secrets,
            clock: time.clock,
            isProtectedDataAvailable: isProtectedDataAvailable,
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
        keepSessionRecordIfNone(.pending)
    }

    /// Writes the session record a sign-in would have left, unless one is there already.
    func keepSessionRecordIfNone(_ handOff: KeptSession.HandOff = .linked) {
        guard (try? secrets.read(AuthModel.sessionKey)) == .some(nil) else { return }
        let record = KeptSession(account: FakeGoogleSignInClient.account, handOff: handOff)
        try? secrets.write(try! JSONEncoder().encode(record), for: AuthModel.sessionKey)
    }

    /// A session the SDK keeps, with its record (written by an earlier sign-in unless already there), restoring
    /// with `result` at the next `start()`.
    func restoreKeptSession(_ result: Result<Bool, GoogleSignInClientError> = .success(true)) {
        keepSessionRecordIfNone()
        google.restoreResult = result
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
        google.signInResult = .success(GoogleSignInResult(serverAuthCode: nil, account: FakeGoogleSignInClient.account))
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

    @Test func inFlightPostThatSucceedsAfterTheDeadlineIsDropped() async throws {
        // Criterion 3: an answer after the deadline changes nothing. The user links again with Link.
        let service = FakeMailServiceClient()
        let (model, signIn) = await signInWithHeldPost(service)

        await time.advance(by: 600)
        #expect(model.handOff == Self.expired)
        #expect(try owed() == nil)

        await service.release(answering: nil)
        await signIn.value

        #expect(model.handOff == Self.expired)
        #expect(try kept()?.handOff == .notLinked(AuthModel.expiredReason))
        #expect(time.pending.isEmpty)
    }

    @Test func postAnswerAfterTheDeadlineBeforeItsTimerRanIsDropped() async throws {
        // Suspended past the deadline with the post out: its timer hasn't run when the answer comes.
        let service = FakeMailServiceClient()
        let (model, signIn) = await signInWithHeldPost(service)
        time.jump(by: 600)

        await service.release(answering: nil)
        await signIn.value

        #expect(model.handOff == Self.expired)
        #expect(try kept()?.handOff == .notLinked(AuthModel.expiredReason))
        #expect(try owed() == nil)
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

        // The refusal is dropped too: the reason stays the expiry's.
        #expect(model.handOff == Self.expired)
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
        restoreKeptSession()
        let service = FakeMailServiceClient()
        let model = makeModel(service: service)
        await model.start()

        #expect(model.handOff == .delivered)
        #expect(await service.postedCodes == [FakeGoogleSignInClient.serverAuthCode])
        #expect(try owed() == nil)
    }

    @Test func owedCodeAtLaunchKeepsItsOriginalDeadline() async throws {
        try keepOwed("owed-code", issuedSecondsAgo: 120)
        restoreKeptSession()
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
        restoreKeptSession()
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
        restoreKeptSession()
        let service = FakeMailServiceClient()
        let model = makeModel(service: service)
        await model.start()

        #expect(await service.postedCodes.isEmpty)
        #expect(try owed() == nil)
        #expect(model.handOff == Self.expired)
    }

    @Test func garbledKeptCodeIsDropped() async throws {
        try secrets.write(Data("plain-old-code".utf8), for: AuthModel.owedCodeKey)
        keepSessionRecordIfNone(.pending)
        restoreKeptSession()
        let service = FakeMailServiceClient()
        let model = makeModel(service: service)
        await model.start()

        #expect(await service.postedCodes.isEmpty)
        #expect(try secrets.read(AuthModel.owedCodeKey) == nil)
        #expect(model.handOff == .notLinked(AuthModel.lostReason))
    }

    @Test func owedCodeIsDroppedAtLaunchWithoutASession() async throws {
        var hookCalls = 0
        try keepOwed("owed-code", issuedSecondsAgo: 30)
        let service = FakeMailServiceClient()
        let model = makeModel(service: service, onSignOut: { hookCalls += 1 })
        await model.start()

        #expect(model.state == .signedOut(nil))
        #expect(await service.postedCodes.isEmpty)
        #expect(try owed() == nil)
        #expect(try kept() == nil)
        #expect(hookCalls == 1) // a record was left with it
    }

    /// A second model on the same Keychain, as after the app is killed and launched again.
    func relaunch(service: FakeMailServiceClient = FakeMailServiceClient()) async -> AuthModel {
        google.simulateRelaunch()
        restoreKeptSession()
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
        restoreKeptSession(.failure(Self.offline))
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
        // A record without an SDK session: its session ended, but maybe before its data was cleared (the app
        // was stopped during the hook, or between the hook and the record's delete). The hook runs first.
        try secrets.write(
            try JSONEncoder().encode(KeptSession(account: FakeGoogleSignInClient.account, handOff: .linked)),
            for: AuthModel.sessionKey
        )
        var hookCalls = 0
        var recordDuringHook: KeptSession?
        let model = makeModel(onSignOut: {
            hookCalls += 1
            recordDuringHook = try? self.kept()
        })
        await model.start()

        #expect(model.state == .signedOut(nil))
        #expect(hookCalls == 1)
        #expect(recordDuringHook?.account == FakeGoogleSignInClient.account) // deleted only after the hook
        #expect(try kept() == nil)
        #expect(google.signOutCount == 0)
    }

    @Test func garbledRecordWithoutASessionRunsTheHookToo() async throws {
        var hookCalls = 0
        try secrets.write(Data("not json".utf8), for: AuthModel.sessionKey)
        let model = makeModel(onSignOut: { hookCalls += 1 })
        await model.start()

        #expect(model.state == .signedOut(nil))
        #expect(hookCalls == 1)
        #expect(try secrets.read(AuthModel.sessionKey) == nil)
    }

    @Test func signOutDuringTheLaunchHookLeavesItSignedOut() async throws {
        keepSessionRecordIfNone()
        let gate = HookGate()
        var hookCalls = 0
        let model = makeModel(onSignOut: {
            hookCalls += 1
            if hookCalls == 1 { await gate.wait() }
        })
        let start = Task { await model.start() }
        await waitUntil { gate.isWaiting }
        #expect(model.state == .starting)

        let signOut = Task { await model.signOut() }
        await waitUntil { model.state == .signedOut(nil) }
        #expect(hookCalls == 1) // sign-out's own run waits for the launch's
        gate.open()
        await start.value
        await signOut.value

        #expect(model.state == .signedOut(nil))
        #expect(hookCalls == 2)
        #expect(try kept() == nil)
    }

    @Test func unreadableSessionRecordEndsTheSession() async throws {
        // Without the record the app can't tell whose session the SDK restored, or whose data it keeps.
        var hookCalls = 0
        try secrets.write(Data("not json".utf8), for: AuthModel.sessionKey)
        try keepOwed("owed-code", issuedSecondsAgo: 30)
        google.restoreResult = .success(true)
        let service = FakeMailServiceClient()
        let model = makeModel(service: service, onSignOut: { hookCalls += 1 })
        await model.start()

        #expect(model.state == .signedOut(.sessionEnded))
        #expect(hookCalls == 1)
        #expect(google.signOutCount == 1)
        #expect(try kept() == nil)
        #expect(try owed() == nil)
        #expect(await service.postedCodes.isEmpty)
    }

    @Test func sessionWithNoRecordEndsAtLaunch() async throws {
        var hookCalls = 0
        google.restoreResult = .success(true) // the SDK has a session; nothing of the app's is kept
        let model = makeModel(onSignOut: { hookCalls += 1 })
        await model.start()

        #expect(model.state == .signedOut(.sessionEnded))
        #expect(hookCalls == 1)
        await #expect(throws: AccessTokenError.needsSignIn) { try await model.accessToken() }
        #expect(google.accessTokenRequests == 0)
    }

    @Test func offlineLaunchWithARecordLackingItsAccountEndsTheSession() async throws {
        // Offline, the SDK names no account either: no account is known, so none is adopted.
        try secrets.write(try JSONEncoder().encode(KeptSession(account: nil, handOff: .linked)), for: AuthModel.sessionKey)
        google.simulateRelaunch()
        google.restoreResult = .failure(Self.offline)
        let model = makeModel()
        await model.start()

        #expect(model.state == .signedOut(.sessionEnded))
        #expect(try kept() == nil)
    }

    @Test func signInWithoutAnAccountIsNotKept() async throws {
        google.signInResult = .success(GoogleSignInResult(serverAuthCode: FakeGoogleSignInClient.serverAuthCode, account: nil))
        let service = FakeMailServiceClient()
        let model = makeModel(service: service)
        await model.start()
        await model.signIn()

        #expect(model.state == .signedOut(.failed(AuthModel.noAccountMessage)))
        #expect(google.signOutCount == 1)
        #expect(await service.postedCodes.isEmpty)
        #expect(try kept() == nil)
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
        #expect(!model.isLinking) // Link can be tapped again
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

    @Test func linkServiceDoesNothingWhileLinkedOrOwed() async {
        let model = makeModel(service: FakeMailServiceClient(answers: [nil, .unreachable]))
        await model.start()
        await model.signIn()
        await model.linkService()
        #expect(google.requestedScopes.count == 1)
    }

    // MARK: - Answers that arrive after their state has gone

    /// Signed in with the service down and the code's post held in flight past its deadline, so Settings reads
    /// not linked (expired) and offers Link.
    func expiredWithHeldPost(_ service: FakeMailServiceClient) async -> (AuthModel, Task<Void, Never>) {
        let (model, signIn) = await signInWithHeldPost(service)
        await time.advance(by: 600)
        expectNotLinked(model, containing: "expired")
        return (model, signIn)
    }

    /// Signed in; the post got 409 and the status check is held in flight past the code's deadline.
    func expiredWithHeldStatusCheck(_ service: FakeMailServiceClient) async -> (AuthModel, Task<Void, Never>) {
        await service.holdNextStatus()
        let model = makeModel(service: service)
        await model.start()
        let signIn = Task { await model.signIn() }
        await waitUntil { await service.isHoldingAStatusCheck }
        time.jump(by: 600)
        expectNotLinked(model, containing: "expired")
        return (model, signIn)
    }

    func pickOtherAccountAtLink() {
        google.signInResult = .success(GoogleSignInResult(serverAuthCode: "other-code", account: FakeGoogleSignInClient.otherAccount))
    }

    @Test func postThatSucceedsAfterLinkPickedAnotherAccountIsIgnored() async throws {
        // Review 6314823275: this answer used to mark the service linked, hiding Link while no token went out.
        let service = FakeMailServiceClient()
        let (model, signIn) = await expiredWithHeldPost(service)
        pickOtherAccountAtLink()
        await model.linkService()
        expectNotLinked(model, containing: "different Google account")

        await service.release(answering: nil)
        await signIn.value

        expectNotLinked(model, containing: "different Google account")
        #expect(try kept()?.handOff == .notLinked(AuthModel.differentAccountReason(
            picked: FakeGoogleSignInClient.otherAccount, expected: FakeGoogleSignInClient.account)))
        #expect(time.pending.isEmpty)
        await #expect(throws: AccessTokenError.refreshUnavailable) { try await model.accessToken() }
        let second = await relaunch()
        expectNotLinked(second, containing: "different Google account")
    }

    @Test func statusCheckThatSaysSignedInAfterLinkPickedAnotherAccountIsIgnored() async throws {
        let service = FakeMailServiceClient(
            answers: [.refused(status: 409, reason: "code_already_used")],
            status: .success(ServiceAuthStatus(configured: true, signedIn: true))
        )
        let (model, signIn) = await expiredWithHeldStatusCheck(service)
        pickOtherAccountAtLink()
        await model.linkService()

        await service.releaseStatus()
        await signIn.value

        expectNotLinked(model, containing: "different Google account")
        #expect(try kept()?.handOff != .linked)
        let second = await relaunch()
        expectNotLinked(second, containing: "different Google account")
    }

    @Test func statusCheckAnswerAfterLinkWithTheSameAccountIsIgnored() async throws {
        let service = FakeMailServiceClient(
            answers: [.refused(status: 409, reason: "code_already_used"), nil],
            status: .success(ServiceAuthStatus(configured: true, signedIn: false))
        )
        let (model, signIn) = await expiredWithHeldStatusCheck(service)
        google.signInResult = .success(GoogleSignInResult(serverAuthCode: "fresh-code", account: FakeGoogleSignInClient.account))
        await model.linkService()
        #expect(model.handOff == .delivered)

        await service.releaseStatus() // says signed out: about the old code, so ignored
        await signIn.value
        #expect(model.handOff == .delivered)
        #expect(try kept()?.handOff == .linked)
    }

    @Test func postThatSucceedsAfterACancelledLinkIsDropped() async throws {
        // The code expired before Link was tapped; cancelling Link doesn't bring it back.
        let service = FakeMailServiceClient()
        let (model, signIn) = await expiredWithHeldPost(service)
        google.signInResult = .failure(.cancelled)
        await model.linkService()

        await service.release(answering: nil)
        await signIn.value
        #expect(model.handOff == Self.expired)
        #expect(try kept()?.handOff == .notLinked(AuthModel.expiredReason))
    }

    @Test func postThatSucceedsAfterAFailedLinkIsDropped() async throws {
        let service = FakeMailServiceClient()
        let (model, signIn) = await expiredWithHeldPost(service)
        google.signInResult = .failure(Self.offline)
        await model.linkService()
        expectNotLinked(model, containing: "Couldn't reach Google")

        await service.release(answering: nil)
        await signIn.value
        expectNotLinked(model, containing: "Couldn't reach Google")
        #expect(try owed() == nil)
        #expect(time.pending.isEmpty)
        // The session itself is untouched.
        #expect(try await model.accessToken() == FakeGoogleSignInClient.accessToken)
    }

    @Test func statusCheckAnswerAfterTheDeadlineIsDropped() async throws {
        let service = FakeMailServiceClient(
            answers: [.refused(status: 409, reason: "code_already_used")],
            status: .success(ServiceAuthStatus(configured: true, signedIn: true))
        )
        let (model, signIn) = await expiredWithHeldStatusCheck(service)
        await service.releaseStatus()
        await signIn.value
        #expect(model.handOff == Self.expired)
        #expect(try kept()?.handOff == .notLinked(AuthModel.expiredReason))
    }

    @Test func linkAfterTheDeadlineWorksWhenTheServiceAlreadyHoldsTheGrant() async throws {
        // The dropped answer was a success: the service holds a grant the app shows as not linked. Link sends a
        // fresh code, which the service takes again (200).
        let service = FakeMailServiceClient(answers: [nil])
        let (model, signIn) = await expiredWithHeldPost(service)
        await service.release(answering: nil)
        await signIn.value
        #expect(model.handOff == Self.expired)

        google.signInResult = .success(GoogleSignInResult(serverAuthCode: "fresh-code", account: FakeGoogleSignInClient.account))
        await model.linkService()

        #expect(model.handOff == .delivered)
        #expect(try kept()?.handOff == .linked)
        #expect(await service.postedCodes.last == "fresh-code")
    }

    @Test func linkAfterTheDeadlineWorksWhenTheServiceAnswers409() async throws {
        // Had the service answered the fresh code 409, its status (signed in) decides, before the new deadline.
        let service = FakeMailServiceClient(
            answers: [.refused(status: 409, reason: "code_already_used")],
            status: .success(ServiceAuthStatus(configured: true, signedIn: true))
        )
        let (model, signIn) = await expiredWithHeldStatusCheck(service)
        await service.releaseStatus()
        await signIn.value
        #expect(model.handOff == Self.expired)

        google.signInResult = .success(GoogleSignInResult(serverAuthCode: "fresh-code", account: FakeGoogleSignInClient.account))
        await model.linkService()

        #expect(model.handOff == .delivered)
        #expect(await service.statusRequests == 2)
        #expect(await service.postedCodes.last == "fresh-code")
    }

    @Test func statusCheckAnswerAfterSignOutIsIgnored() async throws {
        let service = FakeMailServiceClient(
            answers: [.refused(status: 409, reason: "code_already_used")],
            status: .success(ServiceAuthStatus(configured: true, signedIn: true))
        )
        let (model, signIn) = await expiredWithHeldStatusCheck(service)
        await model.signOut()

        await service.releaseStatus()
        await signIn.value
        #expect(model.state == .signedOut(nil))
        #expect(model.handOff == .idle)
        #expect(try kept() == nil)
    }

    @Test func postAnswerAfterARevokedGrantIsIgnored() async throws {
        var hookCalls = 0
        let service = FakeMailServiceClient()
        await service.holdNextPost()
        let model = makeModel(service: service, onSignOut: { hookCalls += 1 })
        await model.start()
        let signIn = Task { await model.signIn() }
        await waitUntil { await service.isHoldingAPost }
        google.accessTokenResult = .failure(.needsSignIn)
        await #expect(throws: AccessTokenError.needsSignIn) { try await model.accessToken() }

        await service.release(answering: nil)
        await signIn.value
        #expect(model.state == .signedOut(.sessionEnded))
        #expect(model.handOff == .idle)
        #expect(try kept() == nil)
        #expect(hookCalls == 1)
    }

    @Test func refreshThatSucceedsAfterSignOutGivesNoToken() async throws {
        restoreKeptSession()
        let model = makeModel()
        await model.start()
        google.holdNextAccessToken()
        let refresh = Task { try await model.accessToken() }
        await waitUntil { google.isHoldingAnAccessToken }

        await model.signOut()
        google.releaseAccessToken()

        await #expect(throws: AccessTokenError.needsSignIn) { try await refresh.value }
    }

    @Test func refreshRefusedInAnEndedSessionDoesNotEndTheNextOne() async throws {
        var hookCalls = 0
        restoreKeptSession()
        let model = makeModel(onSignOut: { hookCalls += 1 })
        await model.start()
        google.holdNextAccessToken()
        let refresh = Task { try await model.accessToken() }
        await waitUntil { google.isHoldingAnAccessToken }

        await model.signOut()
        let signIn = Task { await model.signIn() } // a new session, while the old refresh is still out
        await waitUntil { model.state == .signingIn }
        for _ in 0..<50 { await Task.yield() }
        #expect(google.requestedScopes.isEmpty) // Google's sheet waits for the refresh
        google.accessTokenResult = .failure(.needsSignIn)
        google.releaseAccessToken()

        await #expect(throws: AccessTokenError.needsSignIn) { try await refresh.value }
        await signIn.value
        #expect(model.state == .signedIn)
        #expect(hookCalls == 1) // the first sign-out only
        #expect(try kept() != nil)
        #expect(google.overlappingCalls == 0)
    }

    @Test func refreshOutWhenLinkStartsAnswersBeforeLinksSheetShows() async throws {
        // Link's sheet queues behind the refresh, so the refresh answers for the session's account. Once Link has
        // picked another account, the next refresh gives no token.
        let model = makeModel(service: FakeMailServiceClient(answers: [.refused(status: 400, reason: "code_rejected")]))
        await model.start()
        await model.signIn()
        google.holdNextAccessToken()
        let refresh = Task { try await model.accessToken() }
        await waitUntil { google.isHoldingAnAccessToken }

        pickOtherAccountAtLink()
        google.holdNextSignIn() // the user takes a moment over Google's sheet
        let link = Task { await model.linkService() }
        await waitUntil { model.isLinking }
        for _ in 0..<50 { await Task.yield() }
        #expect(google.requestedScopes.count == 1) // Link's sheet waits for the refresh
        google.releaseAccessToken()

        #expect(try await refresh.value == FakeGoogleSignInClient.accessToken)
        await waitUntil { google.isHoldingASignIn }
        google.releaseSignIn()
        await link.value
        expectNotLinked(model, containing: "different Google account")
        await #expect(throws: AccessTokenError.refreshUnavailable) { try await model.accessToken() }
        #expect(google.overlappingCalls == 0)
        #expect(google.droppedCalls == 0)
    }

    @Test func linkAnswerAfterSignOutIsIgnored() async throws {
        let service = FakeMailServiceClient(answers: [.refused(status: 400, reason: "code_rejected"), nil])
        let model = makeModel(service: service)
        await model.start()
        await model.signIn()
        google.holdNextSignIn()
        let link = Task { await model.linkService() }
        await waitUntil { google.isHoldingASignIn }

        await model.signOut()
        google.releaseSignIn()
        await link.value

        #expect(model.state == .signedOut(nil))
        #expect(model.handOff == .idle)
        #expect(await service.postedCodes.count == 1)
        #expect(try kept() == nil)
    }

    @Test func refreshWhileLinkIsOutAsksGoogleNothing() async throws {
        // A refresh can't learn of a revoked grant while Link's sheet is up: it doesn't ask Google then.
        let service = FakeMailServiceClient(answers: [.refused(status: 400, reason: "code_rejected"), nil])
        let model = makeModel(service: service)
        await model.start()
        await model.signIn()
        google.holdNextSignIn()
        let link = Task { await model.linkService() }
        await waitUntil { google.isHoldingASignIn }

        google.accessTokenResult = .failure(.needsSignIn)
        await #expect(throws: AccessTokenError.refreshUnavailable) { try await model.accessToken() }
        #expect(google.accessTokenRequests == 0)
        google.releaseSignIn()
        await link.value

        #expect(model.handOff == .delivered)
        #expect(google.overlappingCalls == 0)
        // Once Link has answered, the next refresh asks Google and learns the grant is gone.
        await #expect(throws: AccessTokenError.needsSignIn) { try await model.accessToken() }
        #expect(model.state == .signedOut(.sessionEnded))
    }

    @Test func deadlineTimerThatFiresWhileLinkIsUpChangesNothingOfTheNewCode() async throws {
        let service = FakeMailServiceClient(answers: [.unreachable, nil])
        let model = makeModel(service: service)
        await model.start()
        await model.signIn()
        time.jump(by: 600) // suspended past the deadline: Settings reads expired, the timer hasn't run
        google.holdNextSignIn()
        google.signInResult = .success(GoogleSignInResult(serverAuthCode: "fresh-code", account: FakeGoogleSignInClient.account))
        let link = Task { await model.linkService() }
        await waitUntil { google.isHoldingASignIn }

        await time.runOverdue() // the old code's deadline and retry fire while Google's sheet is up
        expectNotLinked(model, containing: "expired")
        google.releaseSignIn()
        await link.value

        #expect(model.handOff == .delivered)
        #expect(await service.postedCodes.last == "fresh-code")
        #expect(time.pending.isEmpty)
    }

    @Test func signInAnswerAfterSignOutIsDropped() async throws {
        let service = FakeMailServiceClient()
        let model = makeModel(service: service)
        await model.start()
        google.holdNextSignIn()
        let signIn = Task { await model.signIn() }
        await waitUntil { google.isHoldingASignIn }

        await model.signOut()
        google.releaseSignIn()
        await signIn.value

        #expect(model.state == .signedOut(nil))
        #expect(await service.postedCodes.isEmpty)
        #expect(try kept() == nil)
    }

    @Test func signInIsRefusedWhileTheRestoreIsOut() async throws {
        restoreKeptSession()
        google.holdNextRestore()
        let model = makeModel()
        let start = Task { await model.start() }
        await waitUntil { google.isHoldingARestore }

        await model.signIn()
        #expect(google.requestedScopes.isEmpty)
        google.releaseRestore()
        await start.value
        #expect(model.state == .signedIn)
    }

    @Test func restoreAnswerAfterSignOutIsDropped() async throws {
        restoreKeptSession()
        google.holdNextRestore()
        let model = makeModel()
        let start = Task { await model.start() }
        await waitUntil { google.isHoldingARestore }

        await model.signOut()
        google.releaseRestore()
        await start.value

        #expect(model.state == .signedOut(nil))
        #expect(try kept() == nil)
    }

    @Test func signInWaitsForTheSignOutHookThenKeepsTheNewSession() async throws {
        var hookCalls = 0
        let gate = HookGate()
        let model = makeModel(onSignOut: {
            hookCalls += 1
            await gate.wait()
        })
        await model.start()
        await model.signIn()
        let signOut = Task { await model.signOut() }
        await waitUntil { gate.isWaiting }

        let signIn = Task { await model.signIn() }
        await waitUntil { model.state == .signingIn }
        for _ in 0..<50 { await Task.yield() }
        // Google's sheet waits for the hook, so a new session can't open on the old one's data.
        #expect(google.requestedScopes.count == 1)
        #expect(try kept() != nil) // the old record, still there while its hook runs

        gate.open()
        await signOut.value
        await signIn.value

        #expect(model.state == .signedIn)
        #expect(model.handOff == .delivered)
        #expect(try kept()?.handOff == .linked)
        #expect(google.requestedScopes.count == 2)
        #expect(hookCalls == 1) // the old record went with its hook, so sign-in found none left
    }

    @Test func signOutAnswerDuringSignInsWaitForTheHookDropsTheSignIn() async throws {
        let gate = HookGate()
        var hookCalls = 0
        let model = makeModel(onSignOut: {
            hookCalls += 1
            if hookCalls == 1 { await gate.wait() }
        })
        await model.start()
        await model.signIn()
        let firstSignOut = Task { await model.signOut() }
        await waitUntil { gate.isWaiting }
        let signIn = Task { await model.signIn() }
        await waitUntil { model.state == .signingIn }

        let secondSignOut = Task { await model.signOut() } // ends the sign-in while it waits
        await waitUntil { model.state == .signedOut(nil) }
        gate.open()
        await firstSignOut.value
        await secondSignOut.value
        await signIn.value

        #expect(model.state == .signedOut(nil))
        #expect(google.requestedScopes.count == 1) // the waiting sign-in never showed Google's sheet
        #expect(try kept() == nil)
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

    @Test func owedCodeAndRecordGoToTheSecretStoreNotUserDefaults() async throws {
        // The app's store is the Keychain (AppEnvironmentTests checks the app builds it); tests use one in memory.
        let keychain = InMemorySecretStore()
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
        await #expect(throws: AccessTokenError.needsSignIn) { try await model.accessToken() }
    }

    @Test func restoredSessionIsSignedIn() async {
        restoreKeptSession()
        let model = makeModel()
        await model.start()
        #expect(model.state == .signedIn)
        #expect(model.handOff == .delivered) // from the kept record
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
        restoreKeptSession(.failure(Self.offline))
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
        restoreKeptSession(.failure(.failed(domain: "com.google.GIDSignIn", code: -1)))
        let model = makeModel()
        await model.start()
        #expect(model.state == .signedInCantRefresh)
    }

    // MARK: - Access tokens

    @Test func accessTokenComesFromTheSDK() async throws {
        restoreKeptSession()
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
        restoreKeptSession()
        google.accessTokenResult = .failure(Self.offline)
        let model = makeModel()
        await model.start()
        await #expect(throws: AccessTokenError.refreshUnavailable) { try await model.accessToken() }
        #expect(model.state == .signedInCantRefresh)
        #expect(model.isSignedIn)
    }

    @Test func modelIsAnAccessTokenProvider() async throws {
        restoreKeptSession()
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
        restoreKeptSession()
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
        restoreKeptSession(.failure(.needsSignIn))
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
        restoreKeptSession(.failure(Self.offline))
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

    // MARK: - A Keychain that can't be read yet

    /// A kept session, linked, whose restore succeeds, on a store whose reads of `failing` keys throw.
    func keptSessionOnAFlakyStore(failing keys: Set<String>) throws -> FlakySecretStore {
        let store = FlakySecretStore()
        try store.inner.write(
            try JSONEncoder().encode(KeptSession(account: FakeGoogleSignInClient.account, handOff: .linked)),
            for: AuthModel.sessionKey
        )
        google.restoreResult = .success(true)
        store.failReads(of: keys)
        return store
    }

    @Test func recordReadErrorAtLaunchKeepsTheSessionAndReadsAgainOnResume() async throws {
        var hookCalls = 0
        let store = try keptSessionOnAFlakyStore(failing: [AuthModel.sessionKey])
        let model = makeModel(secrets: store, onSignOut: { hookCalls += 1 })
        await model.start()

        #expect(model.state == .signedInCantRefresh)
        #expect(model.isWaitingForKeychain)
        #expect(hookCalls == 0)
        #expect(google.signOutCount == 0)
        #expect(try kept(in: store.inner) != nil)
        // No account to check a token against yet: not a sign-out, and Google isn't asked.
        await #expect(throws: AccessTokenError.refreshUnavailable) { try await model.accessToken() }
        #expect(google.accessTokenRequests == 0)

        await model.resume() // still locked
        #expect(model.state == .signedInCantRefresh)
        #expect(model.isWaitingForKeychain)

        store.failReads(of: [])
        await model.resume()

        #expect(!model.isWaitingForKeychain)
        #expect(model.state == .signedIn)
        #expect(model.handOff == .delivered)
        #expect(try await model.accessToken() == FakeGoogleSignInClient.accessToken)
        #expect(hookCalls == 0)
    }

    @Test func networkReturnRetriesDeviceRegistrationWhileKeychainIsUnreadable() async throws {
        let secrets = try keptSessionOnAFlakyStore(failing: [AuthModel.sessionKey])
        let service = FakeMailServiceClient()
        let auth = makeModel(service: service, secrets: secrets)
        await auth.start()
        try #require(auth.isSignedIn && auth.isWaitingForKeychain)
        let suite = "NetworkReturnPush-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let push = PushRegistration(service: service, defaults: defaults, environment: .sandbox,
                                    startRegistering: {}, stopRegistering: {})
        await push.signedIn().value
        await service.failNextDeviceCalls([.unreachable])
        await push.didReceive(token: Data([0xab])).value
        let syncer = ScriptedSyncer()
        let mail = MailModel(store: try MailStore.inMemory(), syncer: syncer)
        var update: NetworkMonitor.PathUpdate?
        let monitor = PillarApp.makeNetworkMonitor(session: AppSession(auth: auth), mail: mail, push: push,
                                                   watchPaths: { update = $0; return {} })
        defer { withExtendedLifetime(monitor) {} }
        let emit = try #require(update)
        emit(false)
        emit(true)
        let deadline = ContinuousClock.now + .seconds(5)
        while await service.registered.count < 2, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await service.registered.map(\.token) == ["ab", "ab"])
        #expect(auth.isWaitingForKeychain)
        #expect(syncer.calls == 0)
    }

    @Test func owedCodeReadErrorAtLaunchKeepsTheHandOff() async throws {
        let store = try keptSessionOnAFlakyStore(failing: [AuthModel.owedCodeKey])
        let code = OwedCode(code: "owed-code", issuedAt: time.now.addingTimeInterval(-30))
        try store.inner.write(try JSONEncoder().encode(code), for: AuthModel.owedCodeKey)
        try store.inner.write(
            try JSONEncoder().encode(KeptSession(account: FakeGoogleSignInClient.account, handOff: .pending)),
            for: AuthModel.sessionKey
        )
        let service = FakeMailServiceClient()
        let model = makeModel(service: service, secrets: store)
        await model.start()

        #expect(model.state == .signedInCantRefresh)
        #expect(model.isWaitingForKeychain)
        #expect(await service.postedCodes.isEmpty)
        #expect(try owed(in: store.inner) == code) // not dropped
        #expect(try kept(in: store.inner)?.handOff == .pending) // not "lost"

        store.failReads(of: [])
        await model.resume()

        #expect(await service.postedCodes == ["owed-code"])
        #expect(model.handOff == .delivered)
        #expect(model.state == .signedIn)
    }

    @Test func recordFoundMissingOnResumeEndsTheSession() async throws {
        var hookCalls = 0
        let store = try keptSessionOnAFlakyStore(failing: [AuthModel.sessionKey])
        let model = makeModel(secrets: store, onSignOut: { hookCalls += 1 })
        await model.start()
        #expect(model.state == .signedInCantRefresh)

        try store.inner.delete(AuthModel.sessionKey)
        store.failReads(of: [])
        await model.resume()

        #expect(model.state == .signedOut(.sessionEnded))
        #expect(hookCalls == 1)
        #expect(google.signOutCount == 1)
    }

    @Test func signOutWhileWaitingForTheKeychainEndsTheSession() async throws {
        var hookCalls = 0
        let store = try keptSessionOnAFlakyStore(failing: [AuthModel.sessionKey])
        let model = makeModel(secrets: store, onSignOut: { hookCalls += 1 })
        await model.start()

        await model.signOut()

        #expect(model.state == .signedOut(nil))
        #expect(!model.isWaitingForKeychain)
        #expect(hookCalls == 1)
        #expect(try kept(in: store.inner) == nil)
    }

    @Test func recordReadErrorWithoutASessionIsLeftForTheNextSignIn() async throws {
        // Protected data is available (makeModel's default), so the SDK's "no session" stands.
        var hookCalls = 0
        var sheetsBeforeHook: [Int] = []
        let store = try keptSessionOnAFlakyStore(failing: [AuthModel.sessionKey])
        google.restoreResult = .success(false)
        let model = makeModel(secrets: store, onSignOut: {
            hookCalls += 1
            sheetsBeforeHook.append(self.google.requestedScopes.count)
        })
        await model.start()

        #expect(model.state == .signedOut(nil))
        #expect(hookCalls == 0) // whether a record is left can't be told yet
        #expect(try kept(in: store.inner) != nil)

        store.failReads(of: [])
        google.signInResult = .success(GoogleSignInResult(serverAuthCode: "new-code", account: FakeGoogleSignInClient.otherAccount))
        await model.signIn()

        // The old session's data is cleared before Google's sheet shows, and its record replaced.
        #expect(hookCalls == 1)
        #expect(sheetsBeforeHook == [0])
        #expect(model.state == .signedIn)
        #expect(try kept(in: store.inner)?.account == FakeGoogleSignInClient.otherAccount)
    }

    // MARK: - The sign-out hook and the session record

    @Test func signOutDeletesTheRecordOnlyAfterTheHookReturns() async throws {
        let gate = HookGate()
        let model = makeModel(service: FakeMailServiceClient(answers: [.unreachable]), onSignOut: { await gate.wait() })
        await model.start()
        await model.signIn()
        let signOut = Task { await model.signOut() }
        await waitUntil { gate.isWaiting }

        #expect(model.state == .signedOut(nil))
        #expect(try owed() == nil) // the credential goes at once
        #expect(try kept() != nil) // the record says the clear is owed until the hook returns

        gate.open()
        await signOut.value
        #expect(try kept() == nil)
    }

    @Test(arguments: [false, true])
    func failedSignOutWipeIsRetriedBeforeTheStoreCanBeReused(launchFallsBackToMemory: Bool) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "Mail.sqlite")
        let store = try MailStore(url: url)
        let mail = MailModel(store: store, syncer: ScriptedSyncer())
        let first = makeModel(onSignOut: { try await mail.eraseAll() })
        await first.start()
        await first.signIn()
        let mime = Data("Fixture message".utf8)
        #expect(try store.insertOutgoingSend(
            draftID: UUID(), messageID: "<fixture@example.com>", threadID: nil,
            mime: mime, session: store.outgoingSessionMark()))
        let injector = try DatabaseQueue(path: url.path(percentEncoded: false))
        try await injector.write { db in
            try db.execute(sql: """
                CREATE TRIGGER rejectWipe BEFORE DELETE ON outgoingSend
                BEGIN SELECT RAISE(ABORT, 'injected sign-out failure'); END
                """)
        }

        await first.signOut()

        #expect(!first.isSignedIn)
        #expect(try kept()?.cleanupPending == true)
        #expect(try await store.reader.read { try Data.fetchOne($0, sql: "SELECT mime FROM outgoingSend") } == mime)

        google.simulateRelaunch()
        google.restoreResult = .success(false)
        if launchFallsBackToMemory {
            let fallback = AppEnvironment.mail(
                storeURL: folder, client: GmailClient(tokens: first),
                attachmentsFolder: folder.appending(path: "Attachments"), draftURL: folder.appending(path: "Draft.json"))
            #expect(fallback.store.isUnavailableFallback)
            let failedLaunch = makeModel(onSignOut: { try await fallback.eraseAll() })
            #expect(!failedLaunch.canShowCachedMailAtLaunch)
            await failedLaunch.start()
            await failedLaunch.signIn()
            #expect(!failedLaunch.isSignedIn)
            #expect(try kept()?.cleanupPending == true)
            #expect(try await store.reader.read { try Data.fetchOne($0, sql: "SELECT mime FROM outgoingSend") } == mime)
        }
        let reopened = try MailStore(url: url)
        let reopenedMail = MailModel(store: reopened, syncer: ScriptedSyncer())
        let second = makeModel(onSignOut: { try await reopenedMail.eraseAll() })
        #expect(!second.canShowCachedMailAtLaunch)
        await second.start()
        await second.signIn()
        #expect(!second.isSignedIn)
        #expect(try kept()?.cleanupPending == true)

        try await injector.write { try $0.execute(sql: "DROP TRIGGER rejectWipe") }
        await second.signIn()

        #expect(second.isSignedIn)
        #expect(try await reopened.reader.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM outgoingSend") } == 0)
    }

    @Test func appStoppedDuringTheSignOutHookRunsItAgainAtLaunch() async throws {
        let gate = HookGate()
        let first = makeModel(onSignOut: { await gate.wait() })
        await first.start()
        await first.signIn()
        let signOut = Task { await first.signOut() }
        await waitUntil { gate.isWaiting } // "killed" here: the first model never runs again until the end

        var hookCalls = 0
        google.simulateRelaunch()
        google.restoreResult = .success(false) // sign-out forgot the SDK's session before the hook
        let second = makeModel(onSignOut: { hookCalls += 1 })
        await second.start()

        #expect(hookCalls == 1)
        #expect(second.state == .signedOut(nil))
        #expect(try kept() == nil)

        gate.open()
        await signOut.value
    }

    @Test func appStoppedBetweenTheHookAndTheDeleteRunsTheHookAgain() async throws {
        // A record delete that fails leaves what a stop between the hook and the delete leaves: the hook ran, and
        // the record is still there. The hook runs again at the next launch.
        var hookCalls = 0
        let store = FlakySecretStore()
        let first = makeModel(secrets: store, onSignOut: { hookCalls += 1 })
        await first.start()
        await first.signIn()
        store.failDeletes(of: [AuthModel.sessionKey])
        await first.signOut()
        #expect(hookCalls == 1)
        #expect(try kept(in: store.inner) != nil)

        store.failDeletes(of: [])
        google.simulateRelaunch()
        google.restoreResult = .success(false)
        let second = makeModel(secrets: store, onSignOut: { hookCalls += 1 })
        await second.start()

        #expect(hookCalls == 2)
        #expect(second.state == .signedOut(nil))
        #expect(try kept(in: store.inner) == nil)
    }

    @Test func signInFindingARecordLeftRunsTheHookBeforeGooglesSheet() async throws {
        var hookCalls = 0
        var sheetsBeforeHook: [Int] = []
        let store = FlakySecretStore()
        let model = makeModel(secrets: store, onSignOut: {
            hookCalls += 1
            sheetsBeforeHook.append(self.google.requestedScopes.count)
        })
        await model.start()
        await model.signIn()
        store.failDeletes(of: [AuthModel.sessionKey])
        await model.signOut() // the record's delete fails
        store.failDeletes(of: [])

        await model.signIn()

        #expect(hookCalls == 2)
        #expect(sheetsBeforeHook == [1, 1]) // the second run came before the second sheet
        #expect(model.state == .signedIn)
        #expect(try kept(in: store.inner)?.handOff == .linked)
    }

    // MARK: - The launch restore and the token provider

    @Test func accessTokenWhileTheLaunchRestoreIsOutIsNotASignOut() async throws {
        restoreKeptSession()
        google.holdNextRestore()
        let model = makeModel()
        let start = Task { await model.start() }
        await waitUntil { google.isHoldingARestore }

        await #expect(throws: AccessTokenError.refreshUnavailable) { try await model.accessToken() }
        #expect(google.accessTokenRequests == 0)
        #expect(google.overlappingCalls == 0)

        google.releaseRestore()
        await start.value
        #expect(model.state == .signedIn)
        #expect(try await model.accessToken() == FakeGoogleSignInClient.accessToken)
    }

    @Test func accessTokenWhileARestoreFindingNoSessionIsOutThenNeedsSignIn() async throws {
        google.restoreResult = .success(false)
        google.holdNextRestore()
        let model = makeModel()
        let start = Task { await model.start() }
        await waitUntil { google.isHoldingARestore }

        await #expect(throws: AccessTokenError.refreshUnavailable) { try await model.accessToken() }
        google.releaseRestore()
        await start.value

        #expect(model.state == .signedOut(nil))
        await #expect(throws: AccessTokenError.needsSignIn) { try await model.accessToken() }
    }

    /// A silent push that launched the app calls `start()` while the view's own call is restoring: it must see
    /// the restored session, not `.starting`.
    @Test func aSecondStartWaitsForTheLaunchRestore() async {
        restoreKeptSession()
        google.holdNextRestore()
        let model = makeModel()
        let first = Task { await model.start() }
        await waitUntil { google.isHoldingARestore }

        let second = Task { () -> Bool in
            await model.start()
            return model.isSignedIn
        }
        for _ in 0..<50 { await Task.yield() }
        google.releaseRestore()
        await first.value
        #expect(await second.value)
    }

    // MARK: - One call into Google's SDK at a time

    @Test func fakeDropsAHeldSignInWhenARestoreTakesTheSDKsAnswer() async throws {
        // The fake models the SDK's one pending answer, so the tests above and below can show the app never
        // loses one. Called directly, not through the model's queue.
        google.holdNextSignIn()
        let signIn = Task { _ = try? await google.signIn(scopes: [], hint: nil) }
        await waitUntil { google.isHoldingASignIn }
        _ = try await google.restorePreviousSignIn()
        #expect(google.overlappingCalls == 1)
        #expect(google.droppedCalls == 1)
        #expect(!google.isHoldingASignIn) // its answer never comes, as on the SDK
        _ = signIn
    }

    @Test func secondLinkWhileOneIsOutDoesNothing() async throws {
        let service = FakeMailServiceClient(answers: [.refused(status: 400, reason: "code_rejected"), nil])
        let model = makeModel(service: service)
        await model.start()
        await model.signIn()
        google.holdNextSignIn()
        let link = Task { await model.linkService() }
        await waitUntil { google.isHoldingASignIn }
        #expect(model.isLinking)

        await model.linkService() // a double tap

        #expect(google.requestedScopes.count == 2) // the sign-in and one Link
        #expect(google.overlappingCalls == 0)
        google.releaseSignIn()
        await link.value
        #expect(!model.isLinking)
        #expect(model.handOff == .delivered)
        #expect(await service.postedCodes.count == 2)
    }

    @Test func resumeWhileLinkIsOutSkipsTheRefresh() async throws {
        // After an offline launch the SDK has no current user, so a refresh would restore through the SDK.
        try secrets.write(
            try JSONEncoder().encode(KeptSession(account: FakeGoogleSignInClient.account, handOff: .notLinked(AuthModel.expiredReason))),
            for: AuthModel.sessionKey
        )
        google.restoreResult = .failure(Self.offline)
        let service = FakeMailServiceClient()
        let model = makeModel(service: service)
        await model.start()
        #expect(model.state == .signedInCantRefresh)
        google.signInResult = .success(GoogleSignInResult(serverAuthCode: "fresh-code", account: FakeGoogleSignInClient.account))
        google.holdNextSignIn()
        let link = Task { await model.linkService() }
        await waitUntil { google.isHoldingASignIn }

        await model.resume() // the scene goes active as Google's sheet's prompt closes, say

        #expect(google.accessTokenRequests == 0)
        #expect(google.overlappingCalls == 0)
        google.releaseSignIn()
        await link.value
        #expect(model.handOff == .delivered)
        #expect(model.state == .signedIn)
    }

    @Test func linkWaitsForARefreshStillOut() async throws {
        let model = makeModel(service: FakeMailServiceClient(answers: [.refused(status: 400, reason: "code_rejected"), nil]))
        await model.start()
        await model.signIn()
        google.simulateRelaunch() // no current user: the refresh restores through the SDK
        google.holdNextAccessToken()
        let refresh = Task { try await model.accessToken() }
        await waitUntil { google.isHoldingAnAccessToken }

        let link = Task { await model.linkService() }
        await waitUntil { model.isLinking }
        for _ in 0..<50 { await Task.yield() }
        #expect(google.requestedScopes.count == 1) // Google's sheet waits for the refresh

        google.releaseAccessToken()
        _ = try await refresh.value
        await link.value

        #expect(google.requestedScopes.count == 2)
        #expect(google.overlappingCalls == 0)
        #expect(model.handOff == .delivered)
    }

    @Test func linkQueuedBehindARefreshShowsNoSheetAfterSignOut() async throws {
        // Review 6317158681: Settings stays up while Link waits in the queue, so the user can sign out. Google's
        // sheet must not then come up for the ended session.
        let model = makeModel(service: FakeMailServiceClient(answers: [.refused(status: 400, reason: "code_rejected")]))
        await model.start()
        await model.signIn()
        google.simulateRelaunch()
        google.holdNextAccessToken()
        let refresh = Task { try? await model.accessToken() }
        await waitUntil { google.isHoldingAnAccessToken }
        let link = Task { await model.linkService() } // queued behind the refresh
        await waitUntil { model.isLinking }

        await model.signOut()
        google.releaseAccessToken()
        _ = await refresh.value
        await link.value

        #expect(google.requestedScopes.count == 1) // the first sign-in's only
        #expect(!model.isLinking)
        #expect(model.state == .signedOut(nil))
        // The refresh restored the session when it answered. The sign-out queued behind it runs in a task of its
        // own, after Link's: wait for it to have run, not for Link's answer (review 6317473026).
        await waitUntil { google.signOutCount == 2 }
        #expect(google.signOutCount == 2) // at once, then the queued one
        #expect(google.currentAccount == nil)
        await model.signIn() // the queue is clear: sign-in reaches Google's sheet
        #expect(model.state == .signedIn)
        #expect(google.requestedScopes.count == 2)
        #expect(google.overlappingCalls == 0)
    }

    @Test func signInQueuedBehindAnOldRefreshShowsNoSheetAfterSignOut() async throws {
        restoreKeptSession()
        let model = makeModel()
        await model.start()
        google.holdNextAccessToken()
        let refresh = Task { try? await model.accessToken() }
        await waitUntil { google.isHoldingAnAccessToken }
        await model.signOut()
        let signIn = Task { await model.signIn() } // queued behind the old session's refresh
        await waitUntil { model.state == .signingIn }
        for _ in 0..<50 { await Task.yield() }

        await model.signOut()
        google.releaseAccessToken()
        _ = await refresh.value
        await signIn.value
        // The second sign-out dropped the first's queued sign-out and queued its own, which runs in a task of
        // its own once the refresh has answered: wait for it to have run.
        await waitUntil { google.signOutCount == 3 }

        #expect(google.requestedScopes.isEmpty)
        #expect(model.state == .signedOut(nil))
        #expect(google.signOutCount == 3) // one at each sign-out, then the second's queued one
        #expect(google.currentAccount == nil)
    }

    @Test func restoreThatAnswersAfterSignOutLeavesTheSDKSignedOut() async throws {
        // Review 6317158681: GoogleSignIn's restore saves the session it read at its start when it answers, even
        // after a sign-out. The sign-out is queued behind it too.
        restoreKeptSession()
        google.holdNextRestore()
        let model = makeModel()
        let start = Task { await model.start() }
        await waitUntil { google.isHoldingARestore }

        await model.signOut()
        google.releaseRestore()
        await start.value
        // The queued sign-out runs in a task of its own once the restore has answered: wait for it to have run.
        await waitUntil { google.signOutCount == 2 }

        #expect(model.state == .signedOut(nil))
        #expect(google.keptAccount == nil)
        #expect(google.currentAccount == nil)
        #expect(google.signOutCount == 2)
    }

    @Test func serialClientSignOutDropsEveryCallQueuedBeforeIt() async throws {
        let serial = SerialGoogleClient(google)
        google.restoreResult = .success(true)
        google.holdNextSignIn()
        let out = Task { try await serial.signIn(scopes: [], hint: nil) }
        await waitUntil { google.isHoldingASignIn }
        let restore = Task { try await serial.restorePreviousSignIn() }
        let signIn = Task { try await serial.signIn(scopes: [], hint: nil) }
        let oldRefresh = Task { try await serial.freshAccessToken() }
        for _ in 0..<50 { await Task.yield() }

        serial.signOut()
        let newRefresh = Task { try await serial.freshAccessToken() } // not shared with the old one
        google.releaseSignIn()

        _ = try await out.value // already out: it answers
        await #expect(throws: GoogleSignInClientError.cancelled) { try await restore.value }
        await #expect(throws: GoogleSignInClientError.cancelled) { try await signIn.value }
        await #expect(throws: GoogleSignInClientError.cancelled) { try await oldRefresh.value }
        #expect(try await newRefresh.value == FakeGoogleSignInClient.accessToken)
        #expect(google.requestedScopes.count == 1)
        #expect(google.accessTokenRequests == 1)
        // At once, then again once the call out had answered. No wait needed: `newRefresh` is queued behind that
        // sign-out, so it has run by the time `newRefresh` answers above.
        #expect(google.signOutCount == 2)
        #expect(google.overlappingCalls == 0)
    }

    @Test func signInWhileALinkIsOutDoesNothing() async throws {
        let model = makeModel(service: FakeMailServiceClient(answers: [.refused(status: 400, reason: "code_rejected"), nil]))
        await model.start()
        await model.signIn()
        google.holdNextSignIn()
        let link = Task { await model.linkService() }
        await waitUntil { google.isHoldingASignIn }

        await model.signOut() // not reachable from the UI while the sheet is up, but nothing stops a caller
        await model.signIn()

        #expect(model.state == .signedOut(nil))
        #expect(google.requestedScopes.count == 2)
        #expect(google.overlappingCalls == 0)
        google.releaseSignIn()
        await link.value
        #expect(model.state == .signedOut(nil)) // Link's answer belongs to the ended session
        await model.signIn() // once Link has answered, sign-in works
        #expect(model.state == .signedIn)
    }

    // MARK: - The SDK holding another account than the record's

    @Test func launchWhereTheSDKRestoredAnotherAccountOffersLink() async throws {
        // Possible after Keychain writes failed: the record still says linked while the SDK holds another account.
        restoreKeptSession()
        google.keptAccount = FakeGoogleSignInClient.otherAccount
        let model = makeModel()
        await model.start()

        #expect(model.state == .signedIn)
        expectNotLinked(model, containing: "different Google account (sam@example.com)")
        #expect(try kept()?.account == FakeGoogleSignInClient.account)
        await #expect(throws: AccessTokenError.refreshUnavailable) { try await model.accessToken() }

        google.signInResult = .success(GoogleSignInResult(serverAuthCode: "fresh-code", account: FakeGoogleSignInClient.account))
        await model.linkService()
        #expect(model.handOff == .delivered)
        #expect(try await model.accessToken() == FakeGoogleSignInClient.accessToken)
    }

    @Test func refreshFindingAnotherAccountOffersLink() async throws {
        // Offline at launch, the SDK names no account; the first refresh finds the other one.
        restoreKeptSession(.failure(Self.offline))
        google.simulateRelaunch()
        google.keptAccount = FakeGoogleSignInClient.otherAccount
        let model = makeModel()
        await model.start()
        #expect(model.handOff == .delivered)

        await #expect(throws: AccessTokenError.refreshUnavailable) { try await model.accessToken() }

        expectNotLinked(model, containing: "different Google account")
        #expect(model.isSignedIn)
    }

    // MARK: - One call into Google's SDK at a time, for every pair of calls

    @Test func twoResumesAfterAnOfflineLaunchShareOneRestore() async throws {
        // Review 6316498600: the scene going active and the network returning both call resume(). After an
        // offline launch each refresh restores through the SDK, and the second used to take the first's answer.
        restoreKeptSession(.failure(Self.offline))
        let model = makeModel()
        await model.start()
        #expect(model.state == .signedInCantRefresh)
        google.holdNextAccessToken()
        let foreground = Task { await model.resume() }
        await waitUntil { google.isHoldingAnAccessToken }

        let network = Task { await model.resume() }
        for _ in 0..<50 { await Task.yield() }
        #expect(google.droppedCalls == 0)
        #expect(google.overlappingCalls == 0)
        google.releaseAccessToken()
        await foreground.value
        await network.value

        #expect(model.state == .signedIn)
        #expect(google.accessTokenRequests == 1) // the second shared the first's answer
        // Nothing is left waiting: sign-out, then sign-in reaches Google's sheet.
        await model.signOut()
        await model.signIn()
        #expect(model.state == .signedIn)
        #expect(google.droppedCalls == 0)
    }

    @Test func concurrentAccessTokensShareOneRefresh() async throws {
        restoreKeptSession()
        let model = makeModel()
        await model.start()
        google.holdNextAccessToken()
        let first = Task { try await model.accessToken() }
        await waitUntil { google.isHoldingAnAccessToken }
        let second = Task { try await model.accessToken() }
        for _ in 0..<50 { await Task.yield() }

        google.releaseAccessToken()
        #expect(try await first.value == FakeGoogleSignInClient.accessToken)
        #expect(try await second.value == FakeGoogleSignInClient.accessToken)
        #expect(google.accessTokenRequests == 1)
        #expect(google.overlappingCalls == 0)
        // Once answered, a new call asks Google again.
        _ = try await model.accessToken()
        #expect(google.accessTokenRequests == 2)
    }

    @Test func serialClientQueuesEveryKindOfCallBehindTheOneOut() async throws {
        // Every pair of calls that set the SDK's pending answer: a restore, and a refresh that restores, while a
        // sign-in's sheet is up; then a sign-in while a restore is out.
        let serial = SerialGoogleClient(google)
        google.restoreResult = .success(true)
        google.holdNextSignIn()
        let signIn = Task { try await serial.signIn(scopes: [], hint: nil) }
        await waitUntil { google.isHoldingASignIn }
        let restore = Task { try await serial.restorePreviousSignIn() }
        google.simulateRelaunch() // no current user: the refresh restores through the SDK
        let refresh = Task { try await serial.freshAccessToken() }
        for _ in 0..<50 { await Task.yield() }
        #expect(google.droppedCalls == 0)
        #expect(google.overlappingCalls == 0)

        google.releaseSignIn()
        _ = try await signIn.value
        #expect(try await restore.value)
        #expect(try await refresh.value == FakeGoogleSignInClient.accessToken)

        google.holdNextRestore()
        let heldRestore = Task { try await serial.restorePreviousSignIn() }
        await waitUntil { google.isHoldingARestore }
        let secondSignIn = Task { try await serial.signIn(scopes: [], hint: nil) }
        for _ in 0..<50 { await Task.yield() }
        #expect(google.requestedScopes.count == 1) // the sheet waits for the restore
        google.releaseRestore()
        _ = try await heldRestore.value
        _ = try await secondSignIn.value
        #expect(google.requestedScopes.count == 2)
        #expect(google.droppedCalls == 0)
        #expect(google.overlappingCalls == 0)
    }

    @Test func cancelledTokenCallerLeavesNothingWaiting() async throws {
        restoreKeptSession(.failure(Self.offline))
        let model = makeModel(service: FakeMailServiceClient(answers: [.refused(status: 400, reason: "code_rejected"), nil]))
        await model.start()
        google.holdNextAccessToken()
        let refresh = Task { try await model.accessToken() }
        await waitUntil { google.isHoldingAnAccessToken }
        refresh.cancel()
        google.releaseAccessToken()
        _ = try? await refresh.value

        // The queue moved on: a sign-out and a sign-in reach Google's sheet.
        await model.signOut()
        await model.signIn()
        #expect(model.state == .signedIn)
        #expect(google.requestedScopes.count == 1)
    }

    @Test func cancelledLinkCallerStillResetsIsLinking() async throws {
        let model = makeModel(service: FakeMailServiceClient(answers: [.refused(status: 400, reason: "code_rejected"), nil]))
        await model.start()
        await model.signIn()
        google.holdNextSignIn()
        let link = Task { await model.linkService() }
        await waitUntil { google.isHoldingASignIn }
        link.cancel()
        #expect(model.isLinking)

        google.releaseSignIn()
        await link.value
        #expect(!model.isLinking)
        #expect(model.handOff == .delivered)
        #expect(try await model.accessToken() == FakeGoogleSignInClient.accessToken)
    }

    @Test func linksPostDoesNotHoldTokensBack() async throws {
        // Review 6316498600: isLinking used to stay set through the new code's post.
        let service = FakeMailServiceClient(answers: [.refused(status: 400, reason: "code_rejected"), nil])
        let model = makeModel(service: service)
        await model.start()
        await model.signIn()
        await service.holdNextPost()
        let link = Task { await model.linkService() }
        await waitUntil { await service.isHoldingAPost }

        #expect(!model.isLinking)
        #expect(try await model.accessToken() == FakeGoogleSignInClient.accessToken)
        await service.release(answering: nil)
        await link.value
        #expect(model.handOff == .delivered)
    }

    // MARK: - A launch before the first unlock

    /// Whether the device is still before its first unlock.
    @MainActor final class Device {
        var locked = true
    }

    /// A kept, linked session whose record can't be read, with the SDK saying it has no session, as before the
    /// first unlock: GoogleSignIn's `hasPreviousSignIn` can't read its own entry either.
    func lockedLaunch(device: Device, onSignOut: @escaping SignOutHook = {}) async throws -> (AuthModel, FlakySecretStore) {
        let store = try keptSessionOnAFlakyStore(failing: [AuthModel.sessionKey, AuthModel.owedCodeKey])
        google.restoreResult = .success(false)
        let model = makeModel(secrets: store, isProtectedDataAvailable: { !device.locked }, onSignOut: onSignOut)
        await model.start()
        return (model, store)
    }

    @Test func launchBeforeTheFirstUnlockWaitsInsteadOfSigningOut() async throws {
        let device = Device()
        var hookCalls = 0
        let (model, store) = try await lockedLaunch(device: device, onSignOut: { hookCalls += 1 })

        #expect(model.state == .starting)
        #expect(hookCalls == 0)
        #expect(try kept(in: store.inner) != nil)
        await #expect(throws: AccessTokenError.refreshUnavailable) { try await model.accessToken() }
        await model.signIn()
        #expect(google.requestedScopes.isEmpty)

        await model.resume() // still locked
        #expect(model.state == .starting)

        // Unlocked: the SDK reads its session again, and so does the app.
        device.locked = false
        store.failReads(of: [])
        google.restoreResult = .success(true)
        await model.resume()

        #expect(model.state == .signedIn)
        #expect(model.handOff == .delivered)
        #expect(hookCalls == 0)
    }

    @Test func launchBeforeTheFirstUnlockThenNoSessionClearsAsUsual() async throws {
        let device = Device()
        var hookCalls = 0
        let (model, store) = try await lockedLaunch(device: device, onSignOut: { hookCalls += 1 })
        #expect(model.state == .starting)

        device.locked = false
        store.failReads(of: []) // the SDK still has no session: the record is a leftover
        await model.resume()

        #expect(model.state == .signedOut(nil))
        #expect(hookCalls == 1)
        #expect(try kept(in: store.inner) == nil)
    }

    @Test func signOutWhileTheLaunchCantTellEndsIt() async throws {
        var hookCalls = 0
        let (model, store) = try await lockedLaunch(device: Device(), onSignOut: { hookCalls += 1 })
        #expect(model.state == .starting)

        store.failReads(of: [])
        await model.signOut()
        await model.resume() // nothing left to retry

        #expect(model.state == .signedOut(nil))
        #expect(hookCalls == 1)
        #expect(google.signOutCount == 1)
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

/// A sign-out hook that waits until the test opens it.
@MainActor
final class HookGate {
    private var waiter: CheckedContinuation<Void, Never>?
    var isWaiting: Bool { waiter != nil }
    func wait() async { await withCheckedContinuation { waiter = $0 } }
    func open() {
        waiter?.resume()
        waiter = nil
    }
}

/// An in-memory store whose reads or deletes of chosen keys fail, as a Keychain before the first unlock would.
final class FlakySecretStore: SecretStore {
    struct Failures {
        var reads: Set<String> = []
        var deletes: Set<String> = []
    }

    /// What the store holds, read without the failures.
    let inner = InMemorySecretStore()
    private let failures = Mutex(Failures())

    func failReads(of keys: Set<String>) { failures.withLock { $0.reads = keys } }
    func failDeletes(of keys: Set<String>) { failures.withLock { $0.deletes = keys } }

    func read(_ key: String) throws -> Data? {
        if failures.withLock({ $0.reads.contains(key) }) { throw KeychainError(status: errSecInteractionNotAllowed) }
        return try inner.read(key)
    }

    func write(_ data: Data, for key: String) throws {
        try inner.write(data, for: key)
    }

    func delete(_ key: String) throws {
        if failures.withLock({ $0.deletes.contains(key) }) { throw KeychainError(status: errSecInteractionNotAllowed) }
        try inner.delete(key)
    }
}
