import AppKit
import PillarAuthLive
import PillarRoot
import PillarStore
import PillarSync

extension AppPlatform {
    /// The Mac app's. Its files are in its sandbox container, whose place goes by the bundle ID, so none are where another
    /// app keeps its own.
    ///
    /// Tests pass their own `makeGoogle`, `makeSecrets`, `folders` and `fakeFolderParent`, so they reach neither Google, the
    /// Keychain nor the app's files.
    @MainActor
    static func mac(
        makeGoogle: @escaping GoogleClientFactory = {
            googleSignInClient(config: $0, presenter: { NSApplication.shared.keyWindow ?? NSApplication.shared.mainWindow })
        },
        makeSecrets: @escaping SecretStoreFactory = keychainSecretStore(service:accessGroup:),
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
            makeGoogle: makeGoogle, makeSecrets: makeSecrets,
            // A name of the Mac's own, not the iPhone's.
            keychainService: "dev.kylejs.pillar.mac.auth", keychainAccessGroup: nil,
            // An iPhone can launch an app before its first unlock. A Mac runs one only for someone who has logged in.
            isProtectedDataAvailable: { true },
            folders: folders, logSubsystem: "dev.kylejs.pillar", isOnline: NetworkMonitor.isUp,
            fakeFolderParent: fakeFolderParent)
    }
}
