import PillarSync
import Foundation
import PillarService
import os

/// Hands this install's APNs token to the mail service (FR-33), so the service can send it silent pushes.
///
/// The token goes to `PUT /v1/devices/{id}` under a stable install id; sign-out calls `DELETE`. Nothing here asks
/// for alert permission: a silent push needs none, and alerts are a later goal. A failed call never blocks mail
/// (FR-38): the token or the owed removal is kept, and the next launch, sign-in or return of the network sends it
/// again. Calls run one at a time, in the order they were asked, so a late removal can't land after a newer
/// registration. Each call belongs to the sign-in it was asked in: a token is sent only while signed in, and an
/// answer that comes back after that sign-in ended changes nothing.
@MainActor
final class PushRegistration {
    /// The `environment` the service stores with the token: which APNs host it must push to.
    enum Environment: String {
        case sandbox
        case production

        /// A development build gets a sandbox token, TestFlight and the App Store a production one.
        static var current: Environment {
            #if DEBUG
            .sandbox
            #else
            .production
            #endif
        }
    }

    private enum Key {
        static let installID = "PillarPushInstallID"
        static let token = "PillarPushToken"
        static let sentToken = "PillarPushSentToken"
        static let sentEnvironment = "PillarPushSentEnvironment"
        static let removalOwed = "PillarPushRemovalOwed"
    }

    private let service: any MailServiceClient
    private let defaults: UserDefaults
    private let environment: Environment
    private let startRegistering: @MainActor () -> Void
    private let stopRegistering: @MainActor () -> Void
    private var tail: Task<Void, Never>?
    /// Whether a session is in place in this run of the app (`signedIn()` without a later `signedOut()`).
    private var isSignedIn = false
    /// Bumped by each sign-in and sign-out. A call asked in an older one sends nothing and records nothing.
    private var sessionEpoch = 0
    private let log = Logger(subsystem: "dev.kylejs.pillar", category: "push")

    /// - Parameters:
    ///   - startRegistering: asks the system for a device token (`registerForRemoteNotifications()`).
    ///   - stopRegistering: gives it back (`unregisterForRemoteNotifications()`).
    init(
        service: any MailServiceClient,
        defaults: UserDefaults = .standard,
        environment: Environment = .current,
        startRegistering: @escaping @MainActor () -> Void,
        stopRegistering: @escaping @MainActor () -> Void
    ) {
        self.service = service
        self.defaults = defaults
        self.environment = environment
        self.startRegistering = startRegistering
        self.stopRegistering = stopRegistering
    }

    /// This install's id, made once and kept: the service holds one row per id, so a new token replaces the old.
    var installID: String {
        if let id = defaults.string(forKey: Key.installID) { return id }
        let id = UUID().uuidString
        defaults.set(id, forKey: Key.installID)
        return id
    }

    /// A session is in place (after sign-in, and at each launch that restores one): ask the system for the token,
    /// and send one it already gave if the service hasn't taken it.
    @discardableResult
    func signedIn() -> Task<Void, Never> {
        isSignedIn = true
        sessionEpoch += 1
        defaults.set(false, forKey: Key.removalOwed)
        startRegistering()
        let epoch = sessionEpoch
        return enqueue { await $0.sendTokenIfNeeded(epoch: epoch) }
    }

    /// The system gave a device token (`didRegisterForRemoteNotificationsWithDeviceToken`). It is kept, and sent
    /// only while signed in: one that comes after sign-out waits for the next sign-in.
    @discardableResult
    func didReceive(token: Data) -> Task<Void, Never> {
        defaults.set(Self.hex(token), forKey: Key.token)
        let epoch = sessionEpoch
        return enqueue { await $0.sendTokenIfNeeded(epoch: epoch) }
    }

    /// The system couldn't register (offline, or the build lacks the capability). The next launch asks again.
    func didFail(_ error: any Error) {
        log.error("remote notification registration failed: \(logDescription(of: error), privacy: .public)")
    }

    /// Sign-out: gives the token back and asks the service to forget this install. Returns at once; the call
    /// goes out in the background, and if it fails it is owed until a later launch or network return sends it.
    @discardableResult
    func signedOut() -> Task<Void, Never> {
        isSignedIn = false
        sessionEpoch += 1
        defaults.set(true, forKey: Key.removalOwed)
        defaults.removeObject(forKey: Key.sentToken)
        stopRegistering()
        return enqueue { await $0.sendRemovalIfOwed() }
    }

    /// Sends what an earlier failure left: the token while signed in, the removal while signed out.
    @discardableResult
    func retry(isSignedIn: Bool) -> Task<Void, Never> {
        let epoch = sessionEpoch
        return enqueue { push in
            if isSignedIn { await push.sendTokenIfNeeded(epoch: epoch) } else { await push.sendRemovalIfOwed() }
        }
    }

    private func enqueue(_ work: @escaping @MainActor (PushRegistration) async -> Void) -> Task<Void, Never> {
        let previous = tail
        let task = Task { @MainActor in
            await previous?.value
            await work(self)
        }
        tail = task
        return task
    }

    private func sendTokenIfNeeded(epoch: Int) async {
        guard isSignedIn, epoch == sessionEpoch, let token = defaults.string(forKey: Key.token) else { return }
        // A token the service already holds, for this environment, isn't sent again.
        if defaults.string(forKey: Key.sentToken) == token,
           defaults.string(forKey: Key.sentEnvironment) == environment.rawValue { return }
        do {
            try await service.registerDevice(id: installID, token: token, environment: environment.rawValue)
            // Signed out (or out and in again) while the call was out: the removal queued behind it takes the device
            // off the service, so recording it as held would stop the next sign-in sending it.
            guard epoch == sessionEpoch else { return }
            defaults.set(token, forKey: Key.sentToken)
            defaults.set(environment.rawValue, forKey: Key.sentEnvironment)
        } catch {
            log.notice("the mail service didn't take the device token; it is sent on a later launch")
        }
    }

    private func sendRemovalIfOwed() async {
        guard defaults.bool(forKey: Key.removalOwed) else { return }
        do {
            try await service.unregisterDevice(id: installID)
            defaults.set(false, forKey: Key.removalOwed)
            // The service no longer holds the device, whatever an earlier call recorded.
            defaults.removeObject(forKey: Key.sentToken)
            defaults.removeObject(forKey: Key.sentEnvironment)
        } catch {
            log.notice("the mail service didn't take the device removal; it is sent on a later launch")
        }
    }

    /// The token as the service wants it: lower-case hex.
    static func hex(_ token: Data) -> String {
        token.map { String(format: "%02x", $0) }.joined()
    }
}
