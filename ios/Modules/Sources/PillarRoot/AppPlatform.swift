import Foundation
import PillarAuth

/// What an app target gives the root: what only its platform has, and what only its target may say. Nothing here has a
/// default, so an app target that leaves one out doesn't compile, rather than run on another platform's.
public struct AppPlatform {
    /// Builds the real Google client. Only a configured build's own launch calls it; no test does with the real one,
    /// since building it sets up `GIDSignIn.sharedInstance`, which reads and writes the Keychain and UserDefaults.
    public typealias GoogleClientFactory = @MainActor (GoogleConfig) -> any GoogleSignInClient
    /// Builds the store of the app's secrets, in a Keychain service and access group.
    public typealias SecretStoreFactory = @MainActor (_ service: String, _ accessGroup: String?) -> any SecretStore

    let makeGoogle: GoogleClientFactory
    let makeSecrets: SecretStoreFactory
    let configProblem: @MainActor () -> ConfigProblem?
    let keychainService: String
    let keychainAccessGroup: String?
    let isProtectedDataAvailable: @MainActor () -> Bool
    let folders: @MainActor () -> AppFolders
    let logSubsystem: String
    let isOnline: @Sendable () async -> Bool
    #if DEBUG
    let fakeFolderParent: @MainActor () -> URL?
    #endif

    /// - Parameters:
    ///   - configProblem: what this build lacks to keep a sign-in, besides the settings in its Info.plist, or nil. Asked only
    ///     when those are all there. The app then says so, as for a missing setting, and builds neither of the two above.
    ///   - keychainService: the Keychain service the session is kept under. Changing it signs an installed build's user
    ///     out.
    ///   - keychainAccessGroup: the Keychain access group, or nil for the target's own default. Changing it does the same.
    ///   - isProtectedDataAvailable: whether the Keychain's after-first-unlock items can be read now.
    ///   - folders: where the app keeps its files. Asked only for a launch on the real Gmail, so a launch on fakes never
    ///     makes or reads them.
    ///   - logSubsystem: the subsystem the root logs under, the app's bundle ID.
    ///   - isOnline: whether the network is usable, asked before each request for a company's icon.
    ///   - fakeFolderParent: where the fake-data mode makes its folder, `PillarFake`; nil has it work from memory. Asked only
    ///     at a Debug build's launch on fakes, which empties `PillarFake` unless `--pillar-keep-store` is passed. So no two
    ///     copies that run at once may get the same one. An iPhone runs one copy. On a Mac, every copy with the same bundle
    ///     ID shares one container, so a Mac app must pass a folder that only this process uses, such as one named for its
    ///     process ID. With `--pillar-keep-store` that would be a new folder each time: whoever launches the app must then
    ///     name the folder, the same one for each launch that shares the store.
    public init(
        makeGoogle: @escaping GoogleClientFactory, makeSecrets: @escaping SecretStoreFactory,
        configProblem: @escaping @MainActor () -> ConfigProblem?,
        keychainService: String, keychainAccessGroup: String?,
        isProtectedDataAvailable: @escaping @MainActor () -> Bool, folders: @escaping @MainActor () -> AppFolders,
        logSubsystem: String, isOnline: @escaping @Sendable () async -> Bool,
        fakeFolderParent: @escaping @MainActor () -> URL?
    ) {
        self.makeGoogle = makeGoogle
        self.makeSecrets = makeSecrets
        self.configProblem = configProblem
        self.keychainService = keychainService
        self.keychainAccessGroup = keychainAccessGroup
        self.isProtectedDataAvailable = isProtectedDataAvailable
        self.folders = folders
        self.logSubsystem = logSubsystem
        self.isOnline = isOnline
        #if DEBUG
        self.fakeFolderParent = fakeFolderParent
        #endif
    }
}

/// Where the app keeps an account's files. Each is nil when it can't be made: the app then works from memory or a
/// temporary folder until the next launch, never from another place that lasts.
public struct AppFolders {
    let store: URL?
    let draft: URL?
    let attachments: URL?
    let remoteImages: URL?

    /// - Parameters:
    ///   - store: the mail store's database file.
    ///   - draft: compose's kept draft.
    ///   - attachments: the folder of the part bytes.
    ///   - remoteImages: the folder of the remote images. The companies' icons go beside it.
    public init(store: URL?, draft: URL?, attachments: URL?, remoteImages: URL?) {
        self.store = store
        self.draft = draft
        self.attachments = attachments
        self.remoteImages = remoteImages
    }

    #if DEBUG
    /// Everything in one folder, named as an installed app names it: for the fake-data mode and tests.
    init(in folder: URL?) {
        self.init(
            store: folder?.appending(path: "Mail.sqlite"), draft: folder?.appending(path: "Draft.json"),
            attachments: folder?.appending(path: "Attachments", directoryHint: .isDirectory),
            remoteImages: folder?.appending(path: "RemoteImages", directoryHint: .isDirectory))
    }
    #endif
}
