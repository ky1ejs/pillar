import AppKit
import PillarAuth
import PillarAuthLive
import PillarRoot
import PillarStore
import PillarSync
import Security

extension AppPlatform {
    /// The Mac app's. Its files are in its sandbox container, whose place goes by the bundle ID, so none are where another
    /// app keeps its own.
    ///
    /// Tests pass their own `makeGoogle`, `makeSecrets`, `folders` and `fakeFolderParent`, so they reach neither Google, the
    /// Keychain nor the app's files. They are signed with no team, so they also pass `configProblem`.
    @MainActor
    static func mac(
        makeGoogle: @escaping GoogleClientFactory = {
            googleSignInClient(config: $0, presenter: { NSApplication.shared.keyWindow ?? NSApplication.shared.mainWindow })
        },
        makeSecrets: @escaping SecretStoreFactory = keychainSecretStore(service:accessGroup:),
        configProblem: @escaping @MainActor () -> ConfigProblem? = missingTeam,
        folders: @escaping @MainActor () -> AppFolders = {
            AppFolders(
                store: try? MailStore.defaultURL(), draft: try? DraftStore.defaultURL(),
                attachments: try? AttachmentCaches.defaultFolder(), remoteImages: try? RemoteImageCache.defaultFolder())
        },
        fakeFolderParent: @escaping @MainActor () -> URL? = {
            #if DEBUG
            FakeMailFolder.make(in: .cachesDirectory.appending(path: "PillarFakes", directoryHint: .isDirectory))
            #else
            nil
            #endif
        }
    ) -> AppPlatform {
        AppPlatform(
            makeGoogle: makeGoogle, makeSecrets: makeSecrets, configProblem: configProblem,
            // A name of the Mac's own, not the iPhone's. The group is the app's default, the first in its entitlements, which
            // Google's SDK uses too.
            keychainService: "dev.kylejs.pillar.mac.auth", keychainAccessGroup: nil,
            // An iPhone can launch an app before its first unlock. A Mac runs one only for someone who has logged in.
            isProtectedDataAvailable: { true },
            folders: folders, logSubsystem: "dev.kylejs.pillar", isOnline: NetworkMonitor.isUp,
            fakeFolderParent: fakeFolderParent)
    }

    /// `DEVELOPMENT_TEAM`, in a build signed without one. macOS refuses what such a build adds to the Keychain, so a sign-in
    /// would go through in the browser and then fail. Only a build signed with a team has the access group that says
    /// otherwise (`ios/Config/PillarMac.xcconfig`, decision 0195).
    @MainActor
    static func missingTeam() -> ConfigProblem? {
        let groups = SecTaskCreateFromSelf(nil).flatMap {
            SecTaskCopyValueForEntitlement($0, "keychain-access-groups" as CFString, nil)
        }
        return groups == nil ? .missing(setting: "DEVELOPMENT_TEAM") : nil
    }
}
