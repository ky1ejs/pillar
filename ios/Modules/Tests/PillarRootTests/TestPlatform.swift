import Foundation
import PillarAuth
@testable import PillarRoot

extension AppPlatform {
    /// A platform whose names are none of the iPhone app's, so a value the root keeps for itself shows. It has no
    /// folder to give unless a test passes one.
    @MainActor static func test(
        makeGoogle: @escaping GoogleClientFactory = { _ in FakeGoogleSignInClient() },
        makeSecrets: @escaping SecretStoreFactory = { _, _ in InMemorySecretStore() },
        configProblem: @escaping @MainActor () -> ConfigProblem? = { nil },
        isProtectedDataAvailable: @escaping @MainActor () -> Bool = { true },
        folders: @escaping @MainActor () -> AppFolders = { AppFolders(in: nil) },
        logSubsystem: String = "com.example.other", isOnline: @escaping @Sendable () async -> Bool = { false },
        fakeFolderParent: @escaping @MainActor () -> URL? = { nil }
    ) -> AppPlatform {
        AppPlatform(
            makeGoogle: makeGoogle, makeSecrets: makeSecrets, configProblem: configProblem,
            keychainService: "com.example.other.auth", keychainAccessGroup: "TEAM.com.example.other", isProtectedDataAvailable: isProtectedDataAvailable,
            folders: folders, logSubsystem: logSubsystem, isOnline: isOnline, fakeFolderParent: fakeFolderParent)
    }
}

/// The environment of a process that hosts tests: the root then keeps its mail in memory.
let testHost = ["XCTestConfigurationFilePath": "set"]
