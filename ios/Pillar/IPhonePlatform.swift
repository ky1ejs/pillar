import PillarAuthLive
import PillarRoot
import PillarStore
import PillarSync
import UIKit

extension AppPlatform {
    static let keychainSecrets: SecretStoreFactory = keychainSecretStore(service:accessGroup:)

    /// The iPhone app's. Installed builds keep their session, mail, draft and pictures at these names and places:
    /// changing one signs the user out, or leaves what was there behind.
    ///
    /// Tests pass their own `makeGoogle` and `makeSecrets`, so they reach neither Google nor the Keychain.
    @MainActor
    static func iPhone(
        makeGoogle: @escaping GoogleClientFactory = { googleSignInClient(config: $0, presenter: topViewController) },
        makeSecrets: @escaping SecretStoreFactory = keychainSecrets
    ) -> AppPlatform {
        AppPlatform(
            makeGoogle: makeGoogle, makeSecrets: makeSecrets, configProblem: { nil },
            keychainService: "dev.kylejs.pillar.auth", keychainAccessGroup: nil,
            isProtectedDataAvailable: { UIApplication.shared.isProtectedDataAvailable },
            folders: {
                AppFolders(
                    store: try? MailStore.defaultURL(), draft: try? DraftStore.defaultURL(),
                    attachments: try? AttachmentCaches.defaultFolder(), remoteImages: try? RemoteImageCache.defaultFolder())
            },
            logSubsystem: "dev.kylejs.pillar", isOnline: NetworkMonitor.isUp,
            // UI tests keep a store there between launches.
            fakeFolderParent: {
                try? FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            })
    }

    /// The view controller Google's sheet is presented from: the key window's topmost one.
    @MainActor
    private static func topViewController() -> UIViewController? {
        let window = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)
        var top = window?.rootViewController
        while let presented = top?.presentedViewController { top = presented }
        return top
    }
}
