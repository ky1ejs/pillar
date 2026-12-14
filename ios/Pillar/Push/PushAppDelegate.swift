import UIKit

/// What the system calls for remote notifications. SwiftUI has no hook for them, so the app adapts this delegate
/// (`UIApplicationDelegateAdaptor`) and it passes each call to the app's `PushCoordinator`.
@MainActor
final class PushAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        PushCoordinator.current?.registration.didReceive(token: deviceToken)
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: any Error) {
        PushCoordinator.current?.registration.didFail(error)
    }

    func application(
        _ application: UIApplication,
        didReceiveRemoteNotification userInfo: [AnyHashable: Any]
    ) async -> UIBackgroundFetchResult {
        guard let handler = PushCoordinator.current?.handler else { return .noData }
        return await handler.handle()
    }
}

/// The app's push pieces, set once at launch for `PushAppDelegate`, which the system creates itself.
@MainActor
final class PushCoordinator {
    static var current: PushCoordinator?

    let registration: PushRegistration
    let handler: SilentPushHandler

    init(registration: PushRegistration, handler: SilentPushHandler) {
        self.registration = registration
        self.handler = handler
    }
}
