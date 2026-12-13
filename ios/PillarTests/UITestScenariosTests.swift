import Testing
@testable import Pillar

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
        #expect(UITestScenarios.scenarios.count == UITestScenarios.authModes.count * UITestScenarios.serviceModes.count)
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

    @Test func theLabelChangesOnlyAfterTheSwitchIsDone() async throws {
        var done = false
        var labelWhenDone: String?
        let scenarios = try #require(UITestScenarios.listen(
            arguments: ["--pillar-ui-tests", "--pillar-fake-auth=signed-out"]
        ) { _ in
            for _ in 0..<5 { await Task.yield() }
            done = true
        })
        let receiving = Task { @MainActor in
            await scenarios.receive(UITestScenarios.scenarioPrefix + "offline.ok")
        }
        for _ in 0..<3 { await Task.yield() }
        #expect(!done)
        #expect(scenarios.label == "signed-out.ok 0")
        await receiving.value
        labelWhenDone = scenarios.label
        #expect(done)
        #expect(labelWhenDone == "offline.ok 1")
    }

    @Test func aSwitchReplacesTheSignInAndStartsTheViewsAfresh() async {
        let first = AppEnvironment.makeAuth(
            arguments: ["--pillar-fake-auth=signed-in"], info: [:], environment: [:], onSignOut: {}
        )
        let session = AppSession(auth: first)
        await first.start()
        #expect(first.isSignedIn)

        let next = AppEnvironment.makeAuth(
            arguments: ["--pillar-fake-auth=signed-out"], info: [:], environment: [:], onSignOut: {}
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
            arguments: ["--pillar-fake-auth=signed-in"], info: [:], environment: [:],
            onSignOut: {
                // Slow, as a clear of the local store would be.
                for _ in 0..<5 { await Task.yield() }
                cleared = true
            }
        )
        let session = AppSession(auth: first)
        await first.start()

        let next = AppEnvironment.makeAuth(
            arguments: ["--pillar-fake-auth=signed-out"], info: [:], environment: [:], onSignOut: {}
        )
        await session.replace(with: next)
        #expect(cleared)
        #expect(session.auth === next)
    }

    @Test func aSwitchWaitsForASignOutHookTheUserStartedAndStillRuns() async {
        var cleared = false
        let first = AppEnvironment.makeAuth(
            arguments: ["--pillar-fake-auth=signed-in"], info: [:], environment: [:],
            onSignOut: {
                // Slow, as a clear of the local store would be.
                for _ in 0..<20 { await Task.yield() }
                cleared = true
            }
        )
        let session = AppSession(auth: first)
        await first.start()

        // The user taps Sign out: the model is signed out at once and its hook is still running.
        let tap = Task { @MainActor in await first.signOut() }
        for _ in 0..<3 { await Task.yield() }
        #expect(first.state == .signedOut(nil))
        #expect(!cleared)

        let next = AppEnvironment.makeAuth(
            arguments: ["--pillar-fake-auth=signed-out"], info: [:], environment: [:], onSignOut: {}
        )
        await session.replace(with: next)
        #expect(cleared)
        #expect(session.auth === next)
        await tap.value
    }

    @Test func switchesStartedBackToBackRunOneAtATimeAndTheLastWins() async {
        let slow: @MainActor @Sendable () async -> Void = {
            for _ in 0..<5 { await Task.yield() }
        }
        let first = AppEnvironment.makeAuth(
            arguments: ["--pillar-fake-auth=signed-in"], info: [:], environment: [:], onSignOut: slow
        )
        let second = AppEnvironment.makeAuth(
            arguments: ["--pillar-fake-auth=signed-in"], info: [:], environment: [:], onSignOut: slow
        )
        let third = AppEnvironment.makeAuth(
            arguments: ["--pillar-fake-auth=signed-in"], info: [:], environment: [:], onSignOut: {}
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
