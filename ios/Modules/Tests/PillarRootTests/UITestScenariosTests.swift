import PillarAuth
import Testing
@testable import PillarRoot

/// The UI tests switch scenarios in one launch of the app (`UITestScenarios`); their `SharedApp` names these.
@MainActor
struct UITestScenariosTests {
    @Test func namesTheUITestsUseAreStable() {
        #expect(UITestScenarios.argument == "--pillar-ui-tests")
        #expect(UITestScenarios.scenarioPrefix == "dev.kylejs.pillar.ui-tests.scenario.")
        #expect(UITestScenarios.labelID == "ui-test-scenario")
    }

    @Test func aScenarioStandsForTheLaunchArgumentsOfItsModes() {
        #expect(UITestScenarios.arguments(for: "signed-in-expired.ok") == [
            "--pillar-ui-tests", "--pillar-fake-auth=signed-in-expired", "--pillar-fake-service=ok",
        ])
        #expect(UITestScenarios.arguments(for: "signed-out.refuses") == [
            "--pillar-ui-tests", "--pillar-fake-auth=signed-out", "--pillar-fake-service=refuses",
        ])
        #expect(UITestScenarios.arguments(for: "signed-out") == nil)
        #expect(UITestScenarios.arguments(for: "signed-out.ok.ok") == nil)
        #expect(UITestScenarios.arguments(for: "real.ok") == nil)
        #expect(UITestScenarios.arguments(for: "restore-hangs.ok") == [
            "--pillar-ui-tests", "--pillar-fake-auth=restore-hangs", "--pillar-fake-service=ok",
        ])
        #expect(UITestScenarios.scenarios.count
            == UITestScenarios.authModes.count * UITestScenarios.serviceModes.count
            * (1 + 2 * UITestScenarios.gmailModes.count))
        #expect(Set(UITestScenarios.scenarios).count == UITestScenarios.scenarios.count)
    }

    @Test func aScenarioCanNameTheFakeGmailAndKeepTheStore() {
        #expect(UITestScenarios.releaseName == "dev.kylejs.pillar.ui-tests.release-gmail")
        #expect(UITestScenarios.quitName == "dev.kylejs.pillar.ui-tests.quit")
        #expect(UITestScenarios.gmailModes.sorted() == [
            "api-disabled", "archive-refused-once", "archived", "arriving", "arriving-held", "arriving-on-resume-held",
            "avatars", "companies", "company-logo", "fixture", "held", "history-failure-held", "inherited-sender-name", "long-address", "odd-mail", "offline", "recipients",
            "reordering-held", "scope-insufficient", "scrolling", "snooze-mutation-held",
        ])
        #expect(UITestScenarios.arguments(for: "signed-in.ok.arriving-held") == [
            "--pillar-ui-tests", "--pillar-fake-auth=signed-in", "--pillar-fake-service=ok",
            "--pillar-fake-gmail=arriving-held",
        ])
        #expect(UITestScenarios.arguments(for: "offline.ok.offline.keep-store") == [
            "--pillar-ui-tests", "--pillar-fake-auth=offline", "--pillar-fake-service=ok", "--pillar-fake-gmail=offline",
            "--pillar-keep-store",
        ])
        #expect(UITestScenarios.arguments(for: "signed-in.ok.real") == nil)
        #expect(UITestScenarios.arguments(for: "signed-in.ok.fixture.keep") == nil)
        #expect(UITestScenarios.arguments(for: "signed-in.ok.fixture.keep-store.more") == nil)
        #expect(UITestScenarios.scenarios.contains("signed-in.ok.arriving-held.keep-store"))
    }

    @Test func theLaunchLabelNamesTheLaunchsGmailAndStore() throws {
        let plain = try #require(UITestScenarios.listen(
            arguments: ["--pillar-ui-tests", "--pillar-fake-auth=signed-in", "--pillar-fake-gmail=held"]
        ) { _ in })
        #expect(plain.label == "signed-in.ok.held 0")
        let kept = try #require(UITestScenarios.listen(
            arguments: ["--pillar-ui-tests", "--pillar-fake-auth=offline", "--pillar-fake-service=ok", "--pillar-keep-store"]
        ) { _ in })
        #expect(kept.label == "offline.ok.fixture.keep-store 0")
    }

    @Test func listensOnlyWhenAskedAndOnTheFakes() {
        #expect(UITestScenarios.listen(arguments: ["--pillar-fake-auth=signed-out"], onSwitch: { _ in }) == nil)
        #expect(UITestScenarios.listen(arguments: ["--pillar-ui-tests"], onSwitch: { _ in }) == nil)
    }

    @Test func aSwitchBuildsTheScenarioAndCountsIt() async throws {
        var switched: [[String]] = []
        let scenarios = try #require(UITestScenarios.listen(
            arguments: ["--pillar-ui-tests", "--pillar-fake-auth=signed-out"]
        ) { switched.append($0) })
        #expect(scenarios.label == "signed-out.ok 0")

        await scenarios.receive(UITestScenarios.scenarioPrefix + "offline.unreachable")
        #expect(switched == [["--pillar-ui-tests", "--pillar-fake-auth=offline", "--pillar-fake-service=unreachable"]])
        #expect(scenarios.label == "offline.unreachable 1")

        // An unknown name changes nothing.
        await scenarios.receive(UITestScenarios.scenarioPrefix + "nonsense")
        #expect(switched.count == 1)
        #expect(scenarios.label == "offline.unreachable 1")
    }

    @Test func anAppsOwnCommandRunsAndIsNoSwitch() async throws {
        var ran: [String] = []
        let scenarios = try #require(UITestScenarios.listen(
            arguments: ["--pillar-ui-tests", "--pillar-fake-auth=signed-out"],
            commands: ["one": { ran.append("one") }, "two": { ran.append("two") }]
        ) { _ in ran.append("switch") })
        await scenarios.receive("two")
        #expect(ran == ["two"])
        #expect(scenarios.label == "signed-out.ok 0")
    }

    @Test func theLabelChangesOnlyAfterTheSwitchIsDone() async throws {
        // The switch is held open until the test opens `release`, so no count of yields orders the two tasks.
        let started = Latch()
        let release = Latch()
        var hookStarted = false
        var done = false
        var labelWhenDone: String?
        let scenarios = try #require(UITestScenarios.listen(
            arguments: ["--pillar-ui-tests", "--pillar-fake-auth=signed-out"]
        ) { _ in
            hookStarted = true
            started.open()
            await release.wait()
            // Still slow after it is let go, as a sign-out's clear would be.
            for _ in 0..<5 { await Task.yield() }
            done = true
        })
        let receiving = Task { @MainActor in
            await scenarios.receive(UITestScenarios.scenarioPrefix + "offline.ok")
            // A `receive` that never calls the hook opens `started` here, so the test fails instead of hanging.
            started.open()
        }
        await started.wait()
        #expect(hookStarted)
        #expect(!done)
        #expect(scenarios.label == "signed-out.ok 0")
        release.open()
        await receiving.value
        labelWhenDone = scenarios.label
        #expect(done)
        #expect(labelWhenDone == "offline.ok 1")
    }

    @Test func aSwitchReplacesTheSignInAndStartsTheViewsAfresh() async {
        let first = AppEnvironment.makeAuth(
            arguments: ["--pillar-fake-auth=signed-in"], info: [:], environment: [:], platform: .test(), onSignOut: {}
        )
        let session = AppSession(auth: first)
        await first.start()
        #expect(first.isSignedIn)

        let next = AppEnvironment.makeAuth(
            arguments: ["--pillar-fake-auth=signed-out"], info: [:], environment: [:], platform: .test(), onSignOut: {}
        )
        await session.replace(with: next)
        #expect(session.auth === next)
        #expect(session.generation == 1)
        // The replaced model ends signed out, so nothing it scheduled outlives it.
        #expect(!first.isSignedIn)
        #expect(first.state == .signedOut(nil))
    }

    @Test func aSwitchFinishesTheOldSignOutBeforeTheNewSignInStarts() async {
        var cleared = false
        let first = AppEnvironment.makeAuth(
            arguments: ["--pillar-fake-auth=signed-in"], info: [:], environment: [:], platform: .test(),
            onSignOut: {
                // Slow, as a clear of the local store would be.
                for _ in 0..<5 { await Task.yield() }
                cleared = true
            }
        )
        let session = AppSession(auth: first)
        await first.start()

        let next = AppEnvironment.makeAuth(
            arguments: ["--pillar-fake-auth=signed-out"], info: [:], environment: [:], platform: .test(), onSignOut: {}
        )
        await session.replace(with: next)
        #expect(cleared)
        #expect(session.auth === next)
    }

    @Test func aSwitchWaitsForASignOutHookTheUserStartedAndStillRuns() async {
        // The hook runs until the test opens `release`, so no count of yields orders it against the switch.
        let started = Latch()
        let release = Latch()
        var hookStarted = false
        var cleared = false
        var session: AppSession?
        var replacedBeforeCleared: Bool?
        let first = AppEnvironment.makeAuth(
            arguments: ["--pillar-fake-auth=signed-in"], info: [:], environment: [:], platform: .test(),
            onSignOut: {
                hookStarted = true
                started.open()
                await release.wait()
                replacedBeforeCleared = session?.generation != 0
                cleared = true
            }
        )
        session = AppSession(auth: first)
        await first.start()

        // The user taps Sign out: the model is signed out at once and its hook is still running.
        let tap = Task { @MainActor in
            await first.signOut()
            // A sign-out that never runs the hook opens `started` here, so the test fails instead of hanging.
            started.open()
        }
        await started.wait()
        #expect(hookStarted)
        #expect(first.state == .signedOut(nil))
        #expect(!cleared)

        let next = AppEnvironment.makeAuth(
            arguments: ["--pillar-fake-auth=signed-out"], info: [:], environment: [:], platform: .test(), onSignOut: {}
        )
        let replacing = Task { @MainActor in await session?.replace(with: next) }
        // The hook stays held while the switch gets room to run. A switch that waits for the hook is parked
        // behind it however long the room is, so these yields order nothing a pass depends on; they only give a
        // switch that skips the wait the turns it needs (two main-actor jobs) to put `next` in place, which the
        // checks below then catch while the hook is still held.
        for _ in 0..<100 { await Task.yield() }
        #expect(session?.generation == 0)
        #expect(session?.auth === first)
        release.open()
        await replacing.value
        #expect(cleared)
        #expect(replacedBeforeCleared == false)
        #expect(session?.auth === next)
        await tap.value
    }

    @Test func switchesStartedBackToBackRunOneAtATimeAndTheLastWins() async {
        let slow: @MainActor @Sendable () async -> Void = {
            for _ in 0..<5 { await Task.yield() }
        }
        let first = AppEnvironment.makeAuth(
            arguments: ["--pillar-fake-auth=signed-in"], info: [:], environment: [:], platform: .test(), onSignOut: slow
        )
        let second = AppEnvironment.makeAuth(
            arguments: ["--pillar-fake-auth=signed-in"], info: [:], environment: [:], platform: .test(), onSignOut: slow
        )
        let third = AppEnvironment.makeAuth(
            arguments: ["--pillar-fake-auth=signed-in"], info: [:], environment: [:], platform: .test(), onSignOut: {}
        )
        let session = AppSession(auth: first)
        await first.start()
        await second.start()
        await third.start()

        let one = Task { @MainActor in await session.replace(with: second) }
        let two = Task { @MainActor in await session.replace(with: third) }
        await one.value
        await two.value

        #expect(session.auth === third)
        #expect(session.generation == 2)
        // Every model that was replaced ends signed out; none is left running.
        #expect(!first.isSignedIn)
        #expect(!second.isSignedIn)
    }
}

/// A one-way signal on the main actor: `wait()` returns once `open()` has been called, before or after it.
@MainActor
private final class Latch {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        let resumed = waiters
        waiters = []
        for waiter in resumed { waiter.resume() }
    }
}
