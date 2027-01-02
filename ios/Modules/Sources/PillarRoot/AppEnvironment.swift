import Foundation
import MailFeature
import PillarAuth
import PillarAvatars
import PillarContacts
import PillarService
import PillarStore
import PillarSync
import os

/// Builds the app's sign-in from its config, or, in Debug builds, from fakes a launch argument selects.
@MainActor
public enum AppEnvironment {
    #if DEBUG
    /// Debug builds only: `--pillar-fake-auth=<mode>` runs sign-in on fakes, never reaching Google or the service.
    /// Modes: `signed-out` (sign-in succeeds), `signed-in` (a session is restored, the service linked),
    /// `signed-in-expired` (a session is restored whose owed code expired before a relaunch, so the service isn't
    /// linked), `link-other-account` (as `signed-in-expired`, and Link picks another Google account), `offline` (a
    /// session is kept but Google can't be reached), `restore-hangs` (a session is kept and its restore never answers,
    /// as a token refresh on a network that drops it), `gmail-scope-missing` (a session is restored whose account
    /// left the Gmail scope ungranted; the add-scopes sheet grants it), `sign-in-fails`, `not-configured`. `--pillar-fake-service=unreachable` makes
    /// the fake service unreachable; `--pillar-fake-service=refuses` makes it refuse the first code.
    /// `--pillar-ui-tests` beside them lets UI tests switch between these in the running app (`UITestScenarios`).
    public static let fakeAuthArgument = "--pillar-fake-auth="
    static let fakeServiceArgument = "--pillar-fake-service="
    /// Launch-only switch for the fake scheduler, independent of the auth and Gmail fixture modes.

    static let fakeSnoozeUnreachableArgument = "--pillar-fake-snooze-unreachable"
    /// Debug builds only: `--pillar-fake-gmail=<mode>` syncs from `FakeGmailServer` (see its modes). A launch on
    /// fake auth uses its `fixture` mode unless this names another, so no test reaches Gmail. Fake launches keep
    /// their store in a file of their own, emptied at launch unless `--pillar-keep-store` is passed.
    static let fakeGmailArgument = "--pillar-fake-gmail="
    static let keepStoreArgument = "--pillar-keep-store"
    /// Debug builds only: `--pillar-dark-appearance` draws the app's windows dark (`overrideUserInterfaceStyle`,
    /// through `preferredColorScheme`), whatever the simulator's own appearance. The UI tests' dark captures and
    /// dark accessibility audits launch with it, since `XCUIDevice.appearance` doesn't reach the running app on
    /// every simulator (PILLAR-211).
    public static let darkAppearanceArgument = "--pillar-dark-appearance"

    /// Either is set in the process that hosts unit tests: the first by Xcode's own runs, the second by those and by
    /// `scripts/test-mac`, which launches the Mac app with its tests itself.
    static let testHostVariables = ["XCTestConfigurationFilePath", "XCTestBundlePath"]

    /// Whether this process hosts unit tests. Tests never reach Google, the service or the real Keychain, so the
    /// host runs on the fakes even when a local config holds real client IDs.
    public static func isTestHost(_ environment: [String: String]) -> Bool {
        testHostVariables.contains { environment[$0] != nil }
    }
    #endif

    /// - Parameters:
    ///   - platform: what a configured build's sign-in runs on. The fakes use none of it.
    ///   - onSignOut: clears what the app keeps for the account; the local store wires its clear here.
    static func makeAuth(
        arguments: [String],
        info: [String: Any],
        environment: [String: String],
        platform: AppPlatform,
        onSignOut: @escaping SignOutHook
    ) -> AuthModel {
        #if DEBUG
        if let mode = value(of: fakeAuthArgument, in: arguments) {
            return makeFakeAuth(mode: mode, service: value(of: fakeServiceArgument, in: arguments), onSignOut: onSignOut)
        }
        if isTestHost(environment) {
            return makeFakeAuth(mode: "signed-out", service: nil, onSignOut: onSignOut)
        }
        #endif
        let config = AppConfig.load(from: info).flatMap { config in
            platform.configProblem().map(Result.failure) ?? .success(config)
        }
        switch config {
        case .failure(let problem):
            return AuthModel(setup: .notConfigured(problem), secrets: InMemorySecretStore(), onSignOut: onSignOut)
        case .success(let config):
            return AuthModel(
                setup: .configured(
                    google: platform.makeGoogle(config.google),
                    service: HTTPMailServiceClient(baseURL: config.serviceBaseURL)
                ),
                secrets: platform.makeSecrets(platform.keychainService, platform.keychainAccessGroup),
                // The app's Keychain items and the SDK's are readable only after the first unlock.
                isProtectedDataAvailable: platform.isProtectedDataAvailable,
                onSignOut: onSignOut
            )
        }
    }

    /// Builds the mail store and its sync, on the real Gmail or, in Debug builds, on `FakeGmailServer`.
    static func makeMail(
        arguments: [String], info: [String: Any], environment: [String: String], platform: AppPlatform,
        session: AppSession
    ) -> MailModel {
        let accountID: @MainActor @Sendable () -> String? = { session.auth.mailAccountID }
        #if DEBUG
        let fakeMode = value(of: fakeGmailArgument, in: arguments)
            ?? (value(of: fakeAuthArgument, in: arguments) != nil || isTestHost(environment) ? "fixture" : nil)
        if fakeMode != nil {
            let fakeSession = FakeGmailServer.start(isTestHost(environment) ? .offline : fakeGmailMode(in: arguments))
            let client = GmailClient(tokens: session, baseURL: FakeGmailServer.baseURL, session: fakeSession)
            let snoozeService = FakeMailServiceClient(
                snoozeUnreachable: arguments.contains(fakeSnoozeUnreachableArgument))
            if isTestHost(environment) {
                let store = try! MailStore.inMemory()
                let draft = FileManager.default.temporaryDirectory.appending(path: "PillarTestHost-\(UUID()).json")
                let syncer = SyncEngine(client: client, store: store, accountID: accountID, snoozeService: snoozeService)
                return MailModel(store: store, syncer: syncer,
                                 attachments: FakeAttachmentCache(),
                                 sender: MailSenders.gmail(client: client, store: store, syncer: syncer), drafts: DraftStore(url: draft),
                                 contacts: FakeContacts())
            }
            // The draft is kept and emptied with the fake store: a relaunch with `--pillar-keep-store` finds it too.
            let folder = fakeFolder(in: platform.fakeFolderParent(), keep: arguments.contains(keepStoreArgument))
            return mail(folders: AppFolders(in: folder), client: client, logSubsystem: platform.logSubsystem,
                        accountID: accountID, snoozeService: snoozeService,
                        contacts: FakeContacts(arguments: arguments),
                        iconFetcher: DomainIconFetcher(transport: FakeDomainIconTransport(arguments: arguments)),
                        logoRecords: FakeCompanyLogos(arguments: arguments), isOnline: { true })
        }
        #endif
        let snoozeService = try? AppConfig.load(from: info).get()
        return mail(
            folders: platform.folders(), client: GmailClient(tokens: session), logSubsystem: platform.logSubsystem,
            accountID: accountID,
            snoozeService: snoozeService.map { HTTPMailServiceClient(baseURL: $0.serviceBaseURL) },
            contacts: liveContacts(), iconFetcher: .live, logoRecords: CompanyLogoDNS.live,
            isOnline: platform.isOnline)
    }

    /// The mail service the app registers its push token with: the real one for a configured build, a fake on fakes,
    /// and none where sign-in isn't configured, since a push has nothing to sync there.
    public static func makePushService(
        arguments: [String], info: [String: Any], environment: [String: String]
    ) -> (any MailServiceClient)? {
        #if DEBUG
        if value(of: fakeAuthArgument, in: arguments) != nil || isTestHost(environment) {
            return FakeMailServiceClient()
        }
        #endif
        guard case .success(let config) = AppConfig.load(from: info) else { return nil }
        return HTTPMailServiceClient(baseURL: config.serviceBaseURL)
    }

    /// - Parameters:
    ///   - contacts: the phone's Contacts for compose's suggestions and the avatars' photos, or nil for none.
    ///   - iconFetcher: asks companies' sites for their icons; nil asks for none and shows none.
    ///   - logoRecords: says which logo each company publishes (decision 0155); nil looks for none.
    ///   - isOnline: whether the network is usable, asked before each request for an icon.
    private static func mail(
        folders: AppFolders, client: GmailClient, logSubsystem: String,
        accountID: @escaping @MainActor @Sendable () -> String?, snoozeService: (any SnoozeService)?,
        contacts: (any ContactsProviding)?, iconFetcher: DomainIconFetcher?,
        logoRecords: (any CompanyLogoRecords)?, isOnline: @escaping @Sendable () async -> Bool
    ) -> MailModel {
        let log = Logger(subsystem: logSubsystem, category: "mail")
        // A store that can't be opened leaves the app working from memory until the next launch.
        let store = folders.store.flatMap { try? MailStore(url: $0) } ?? {
            log.error("couldn't open the store; using memory")
            return try! MailStore.inMemory(isUnavailableFallback: true)
        }()
        // A folder that can't be made leaves the part bytes in a temporary one until the next launch.
        let attachments = folders.attachments.flatMap {
            try? AttachmentCaches.live(store: store, client: client, folder: $0)
        } ?? {
            log.error("couldn't make the attachments folder; using a temporary one")
            return try! AttachmentCaches.live(
                store: store, client: client,
                folder: FileManager.default.temporaryDirectory.appending(path: "PillarAttachments-\(UUID())"))
        }()
        // Mail stored before the search index existed is indexed now, in the background, never on the main thread
        // at launch (PILLAR-149). Search finds what is indexed so far meanwhile.
        Task.detached(priority: .utility) {
            do { try await store.fillSearchIndex() } catch { log.error("couldn't fill the search index: \(logDescription(of: error), privacy: .public)") }
        }
        // Likewise the recipient index for compose's suggestions (decision 0093), which answers from what is filled so
        // far meanwhile.
        Task.detached(priority: .utility) {
            do { try await store.fillRecipientIndex() } catch {
                log.error("couldn't fill the recipient index: \(logDescription(of: error), privacy: .public)")
            }
        }
        // A draft folder that can't be made is like the attachments folder: the draft then lasts until the system
        // empties the temporary one.
        let draftURL = folders.draft ?? FileManager.default.temporaryDirectory.appending(path: "Draft.json")
        let iconsFolder = folders.remoteImages?.deletingLastPathComponent()
            .appending(path: "DomainIcons", directoryHint: .isDirectory)
        let icons = iconFetcher.flatMap { fetcher in
            iconsFolder.map {
                DomainIcons(store: store, fetcher: fetcher, logoRecords: logoRecords, folder: $0, isOnline: isOnline)
            }
        }
        // Verified mail in the inbox has its company looked up, whichever of the two learns that it is verified
        // (decision 0157). Neither waits for that.
        let onVerifiedMail: @Sendable () -> Void = { Task { @MainActor in icons?.inboxChanged() } }
        // The sync fetches inbox mail's inline images ahead into the same cache the thread view reads, so a message
        // opened while its image is on the way joins that fetch (decision 0071).
        let syncer = SyncEngine(client: client, store: store, attachments: attachments, accountID: accountID,
                                snoozeService: snoozeService, onVerifiedMail: onVerifiedMail)
        return MailModel(
            store: store, syncer: syncer,
            attachments: attachments,
            sender: MailSenders.gmail(client: client, store: store, syncer: syncer), drafts: DraftStore(url: draftURL),
            gmailSearch: GmailThreadSearch(client: client, store: store),
            threadFetcher: ThreadFetcher(client: client, store: store, onVerifiedMail: onVerifiedMail),
            remoteImageCache: folders.remoteImages.map { RemoteImageCache(folder: $0) }, contacts: contacts,
            domainIcons: icons)
    }

    #if DEBUG
    /// The mail a launch on the real Gmail builds, with its files in `folder` and the network up: for the apps' tests,
    /// which pass the rest (decision 0177). `storeURL` is for a store that can't be opened; nil for `Mail.sqlite` in `folder`.
    public static func mail(
        in folder: URL, storeURL: URL? = nil, client: GmailClient,
        accountID: @escaping @MainActor @Sendable () -> String? = { nil }, contacts: (any ContactsProviding)? = nil,
        iconFetcher: DomainIconFetcher? = nil, logoRecords: (any CompanyLogoRecords)? = nil
    ) -> MailModel {
        let folders = AppFolders(in: folder)
        return mail(
            folders: AppFolders(store: storeURL ?? folders.store, draft: folders.draft, attachments: folders.attachments,
                                remoteImages: folders.remoteImages),
            client: client, logSubsystem: "dev.kylejs.pillar.tests", accountID: accountID, snoozeService: nil,
            contacts: contacts, iconFetcher: iconFetcher, logoRecords: logoRecords, isOnline: { true })
    }

    /// The fake Gmail's mode the arguments name, or `fixture`.
    static func fakeGmailMode(in arguments: [String]) -> FakeGmailServer.Mode {
        value(of: fakeGmailArgument, in: arguments).flatMap(FakeGmailServer.Mode.init(rawValue:)) ?? .fixture
    }

    /// The fake-data mode's folder for its store, part bytes and draft, in `parent`, emptied unless `keep`. It has a name
    /// of its own, so emptying it can't touch what else is in `parent`.
    static func fakeFolder(in parent: URL?, keep: Bool) -> URL? {
        guard let folder = parent?.appending(path: "PillarFake", directoryHint: .isDirectory) else { return nil }
        if !keep { try? FileManager.default.removeItem(at: folder) }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// The value of the last argument with this prefix.
    public static func value(of prefix: String, in arguments: [String]) -> String? {
        arguments.last { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }
    }

    /// Sign-in on the fakes `--pillar-fake-auth=<mode>` and `--pillar-fake-service=<service>` select.
    private static func makeFakeAuth(mode: String, service: String?, onSignOut: @escaping SignOutHook) -> AuthModel {
        if mode == "not-configured" {
            return AuthModel(
                setup: .notConfigured(.missing(setting: AppConfig.Setting.clientID)),
                secrets: InMemorySecretStore(),
                onSignOut: onSignOut
            )
        }
        let google = FakeGoogleSignInClient()
        let secrets = InMemorySecretStore()
        let offline = GoogleSignInClientError.unavailable(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)
        switch mode {
        case "signed-in":
            google.restoreResult = .success(true)
            secrets.keepSession()
        case "signed-in-expired":
            google.restoreResult = .success(true)
            secrets.keepSession(notLinked: AuthModel.expiredReason)
        case "link-other-account":
            google.restoreResult = .success(true)
            secrets.keepSession(notLinked: AuthModel.expiredReason)
            google.signInResult = .success(GoogleSignInResult(
                serverAuthCode: "fake-other-server-auth-code",
                account: FakeGoogleSignInClient.otherAccount
            ))
        case "offline":
            // A kept session whose restore can't reach Google.
            google.restoreResult = .failure(offline)
            secrets.keepSession()
            google.accessTokenResult = .failure(offline)
        case "restore-hangs":
            google.restoreResult = .success(true)
            google.holdNextRestore()
            secrets.keepSession()
        case "gmail-scope-missing":
            google.restoreResult = .success(true)
            google.keptGrantedScopes = FakeGoogleSignInClient.identityScopes
            secrets.keepSession()
        case "sign-in-fails":
            google.signInResult = .failure(offline)
        default:
            break
        }
        let answers: [MailServiceError?] = switch service {
        case "unreachable": [.unreachable]
        // Refuses the first code, then takes the next, so linking again from Settings works.
        case "refuses": [.refused(status: 400, reason: "code_rejected"), nil]
        default: []
        }
        let fakeService = FakeMailServiceClient(answers: answers)
        return AuthModel(
            setup: .configured(google: google, service: fakeService),
            secrets: secrets,
            onSignOut: onSignOut
        )
    }
    #endif
}
