import Foundation
import Testing
@testable import Pillar

@MainActor
struct PushRegistrationTests {
    let defaults: UserDefaults
    let service = FakeMailServiceClient()
    let asks = Counter()

    @MainActor final class Counter {
        var start = 0
        var stop = 0
    }

    init() {
        let name = "PushRegistrationTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
    }

    func make(environment: PushRegistration.Environment = .sandbox) -> PushRegistration {
        let asks = asks
        return PushRegistration(
            service: service, defaults: defaults, environment: environment,
            startRegistering: { asks.start += 1 }, stopRegistering: { asks.stop += 1 })
    }

    /// A registration with a session in place, as after sign-in: the system is asked for a token only then.
    func makeSignedIn(environment: PushRegistration.Environment = .sandbox) async -> PushRegistration {
        let push = make(environment: environment)
        await push.signedIn().value
        return push
    }

    /// Lets other tasks run until `condition` holds.
    func waitUntil(_ condition: () async -> Bool) async {
        for _ in 0..<1000 {
            if await condition() { return }
            await Task.yield()
        }
        Issue.record("condition never held")
    }

    let token = Data([0xAB, 0x01, 0xFF])

    @Test func signInAsksTheSystemWithoutAnAlertPrompt() async {
        let push = make()
        await push.signedIn().value
        #expect(asks.start == 1)
        // Nothing to send until the system gives a token.
        #expect(await service.registered.isEmpty)
    }

    @Test func sendsTheTokenAsHexWithTheInstallIDAndEnvironment() async {
        let push = await makeSignedIn(environment: .production)
        await push.didReceive(token: token).value
        let sent = await service.registered
        #expect(sent == [RegisteredDevice(id: push.installID, token: "ab01ff", environment: "production")])
    }

    @Test func theInstallIDIsStableAcrossLaunches() {
        let first = make().installID
        #expect(make().installID == first)
        #expect(UUID(uuidString: first) != nil)
    }

    @Test func doesNotSendATokenTheServiceHolds() async {
        let push = await makeSignedIn()
        await push.didReceive(token: token).value
        await push.didReceive(token: token).value
        await push.retry(isSignedIn: true).value
        #expect(await service.registered.count == 1)
    }

    @Test func sendsAChangedTokenOrEnvironment() async {
        await makeSignedIn().didReceive(token: token).value
        await makeSignedIn().didReceive(token: Data([1, 2])).value
        await makeSignedIn(environment: .production).didReceive(token: Data([1, 2])).value
        #expect(await service.registered.map(\.token) == ["ab01ff", "0102", "0102"])
    }

    @Test func aFailedHandOffIsSentAgainOnTheNextLaunch() async {
        await service.failNextDeviceCalls([.unreachable])
        await makeSignedIn().didReceive(token: token).value
        #expect(await service.registered.count == 1)

        // The next launch: a new object over the same defaults, as the restored session calls it.
        await make().signedIn().value
        let sent = await service.registered
        #expect(sent.count == 2)
        #expect(sent.last?.token == "ab01ff")
        await make().signedIn().value
        #expect(await service.registered.count == 2)
    }

    @Test func aRefusedHandOffDoesNotThrowOrBlock() async {
        await service.failNextDeviceCalls([.refused(status: 500, reason: nil)])
        await makeSignedIn().didReceive(token: token).value
        #expect(await service.registered.count == 1)
    }

    @Test func signOutDeletesTheDeviceAndGivesTheTokenBack() async {
        let push = await makeSignedIn()
        await push.didReceive(token: token).value
        await push.signedOut().value
        #expect(asks.stop == 1)
        #expect(await service.unregistered == [push.installID])
        // Nothing is owed any more.
        await push.retry(isSignedIn: false).value
        #expect(await service.unregistered.count == 1)
    }

    @Test func aFailedDeleteIsOwedUntilItGoesThrough() async {
        await service.failNextDeviceCalls([.unreachable])
        let push = make()
        await push.signedOut().value
        #expect(await service.unregistered.count == 1)
        await make().retry(isSignedIn: false).value
        #expect(await service.unregistered.count == 2)
        await make().retry(isSignedIn: false).value
        #expect(await service.unregistered.count == 2)
    }

    @Test func signingInAgainSendsTheSameTokenAndDropsAnOwedDelete() async {
        await service.failNextDeviceCalls([nil, .unreachable])
        let push = await makeSignedIn()
        await push.didReceive(token: token).value
        await push.signedOut().value
        await push.signedIn().value
        let sent = await service.registered
        #expect(sent.count == 2)
        #expect(Set(sent.map(\.id)).count == 1)
        await push.retry(isSignedIn: false).value
        #expect(await service.unregistered.count == 1)
    }

    /// Review 6323940992: a PUT still out at sign-out ends after it. It must not record the token as held, or the
    /// next sign-in would skip the PUT while the DELETE behind it has taken the device off the service.
    @Test func aRegistrationThatEndsAfterSignOutIsNotRecorded() async {
        let push = await makeSignedIn()
        await service.holdNextRegistration()
        let put = push.didReceive(token: token)
        await waitUntil { await service.isHoldingARegistration }
        let out = push.signedOut()
        await service.releaseRegistration()
        await put.value
        await out.value
        #expect(await service.unregistered == [push.installID])

        await push.signedIn().value
        // APNs hands back the same token.
        await push.didReceive(token: token).value
        #expect(await service.registered.count == 2)
    }

    @Test func aRegistrationThatEndsAfterSignOutAndInAgainIsSentAgain() async {
        let push = await makeSignedIn()
        await service.holdNextRegistration()
        let put = push.didReceive(token: token)
        await waitUntil { await service.isHoldingARegistration }
        push.signedOut()
        let again = push.signedIn()
        await service.releaseRegistration()
        await put.value
        await again.value
        // The new sign-in sends its own PUT, which the service holds now.
        #expect(await service.registered.count == 2)
        await push.didReceive(token: token).value
        #expect(await service.registered.count == 2)
    }

    @Test func aTokenThatComesAfterSignOutWaitsForTheNextSignIn() async {
        let push = await makeSignedIn()
        await push.signedOut().value
        await push.didReceive(token: token).value
        await push.retry(isSignedIn: true).value
        #expect(await service.registered.isEmpty)

        await push.signedIn().value
        #expect(await service.registered.map(\.token) == ["ab01ff"])
    }

    @Test func hexIsLowerCase() {
        #expect(PushRegistration.hex(Data([0x0A, 0xBC])) == "0abc")
    }
}
