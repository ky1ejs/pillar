import Foundation
import MailFeature
import PillarAuth
import PillarAuthLive
import PillarAvatars
import PillarContacts
import PillarService
import PillarStore
import PillarSync
import UIKit
import os

/// Builds the app's sign-in from its config, or, in Debug builds, from fakes a launch argument selects.
@MainActor
enum AppEnvironment {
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
    static let fakeAuthArgument = "--pillar-fake-auth="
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
    static let darkAppearanceArgument = "--pillar-dark-appearance"

    /// Set by XCTest in the process that hosts unit tests.
    static let testHostVariable = "XCTestConfigurationFilePath"

    /// Whether this process hosts unit tests. Tests never reach Google, the service or the real Keychain, so the
    /// host runs on the fakes even when a local config holds real client IDs.
    static func isTestHost(_ environment: [String: String]) -> Bool {
        environment[testHostVariable] != nil
    }
    #endif

    /// Builds the real Google client. Only the app's own launch calls it; no test does, since building it sets up
    /// `GIDSignIn.sharedInstance`, which reads and writes the Keychain and UserDefaults.
    typealias GoogleClientFactory = @MainActor (GoogleConfig) -> any GoogleSignInClient

    /// Builds the store of the app's secrets, in a Keychain service and access group.
    typealias SecretStoreFactory = @MainActor (_ service: String, _ accessGroup: String?) -> any SecretStore
    static let keychainSecrets: SecretStoreFactory = keychainSecretStore(service:accessGroup:)

    /// - Parameters:
    ///   - onSignOut: clears what the app keeps for the account; the local store wires its clear here.
    ///   - makeGoogle: builds the Google client for a configured build. Tests pass their own, so they can check
    ///     this branch without building the SDK.
    ///   - makeSecrets: builds the secret store for a configured build. Tests pass their own, as for `makeGoogle`.
    static func makeAuth(
        arguments: [String],
        info: [String: Any],
        environment: [String: String],
        onSignOut: @escaping SignOutHook,
        makeGoogle: GoogleClientFactory = { googleSignInClient(config: $0, presenter: topViewController) },
        makeSecrets: SecretStoreFactory = keychainSecrets
    ) -> AuthModel {
        #if DEBUG
        if let mode = value(of: fakeAuthArgument, in: arguments) {
            return makeFakeAuth(mode: mode, service: value(of: fakeServiceArgument, in: arguments), onSignOut: onSignOut)
        }
        if isTestHost(environment) {
            return makeFakeAuth(mode: "signed-out", service: nil, onSignOut: onSignOut)
        }
        #endif
        switch AppConfig.load(from: info) {
        case .failure(let problem):
            return AuthModel(setup: .notConfigured(problem), secrets: InMemorySecretStore(), onSignOut: onSignOut)
        case .success(let config):
            return AuthModel(
                setup: .configured(
                    google: makeGoogle(config.google),
                    service: HTTPMailServiceClient(baseURL: config.serviceBaseURL)
                ),
                // Installed builds keep the session under this service, in the app's default access group. Changing
                // either signs their user out.
                secrets: makeSecrets("dev.kylejs.pillar.auth", nil),
                // The app's Keychain items and the SDK's are readable only after the first unlock.
                isProtectedDataAvailable: { UIApplication.shared.isProtectedDataAvailable },
                onSignOut: onSignOut
            )
        }
    }

    /// The view controller Google's sheet is presented from: the key window's topmost one.
    private static func topViewController() -> UIViewController? {
        let window = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)
        var top = window?.rootViewController
        while let presented = top?.presentedViewController { top = presented }
        return top
    }

    /// Builds the mail store and its sync, on the real Gmail or, in Debug builds, on `FakeGmailServer`.
    static func makeMail(
        arguments: [String], info: [String: Any], environment: [String: String], session: AppSession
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
            let folder = fakeFolder(keep: arguments.contains(keepStoreArgument))
            return mail(storeURL: folder?.appending(path: "Mail.sqlite"), client: client, accountID: accountID,
                        attachmentsFolder: folder?.appending(path: "Attachments", directoryHint: .isDirectory),
                        draftURL: folder?.appending(path: "Draft.json"), snoozeService: snoozeService,
                        contacts: FakeContacts(arguments: arguments),
                        iconFetcher: DomainIconFetcher(transport: FakeDomainIconTransport(arguments: arguments)),
                        logoRecords: FakeCompanyLogos(arguments: arguments), isOnline: { true })
        }
        #endif
        let snoozeService = try? AppConfig.load(from: info).get()
        return mail(
            storeURL: try? MailStore.defaultURL(), client: GmailClient(tokens: session), accountID: accountID,
            draftURL: try? DraftStore.defaultURL(),
            snoozeService: snoozeService.map { HTTPMailServiceClient(baseURL: $0.serviceBaseURL) },
            contacts: liveContacts(), iconFetcher: .live, logoRecords: CompanyLogoDNS.live)
    }

    /// The mail service the app registers its push token with: the real one for a configured build, a fake on fakes,
    /// and none where sign-in isn't configured, since a push has nothing to sync there.
    static func makePushService(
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
    ///   - attachmentsFolder: where the part bytes go, or nil for `Application Support/Pillar/Attachments`. The remote
    ///     images and the domain icons go beside it.
    ///   - contacts: the phone's Contacts for compose's suggestions and the avatars' photos, or nil for none.
    ///   - iconFetcher: asks companies' sites for their icons; nil asks for none and shows none.
    ///   - logoRecords: says which logo each company publishes (decision 0155); nil looks for none.
    ///   - isOnline: whether the network is usable, asked before each request for an icon.
    static func mail(
        storeURL: URL?, client: GmailClient, accountID: @escaping @MainActor @Sendable () -> String? = { nil },
        attachmentsFolder: URL? = nil, draftURL: URL?, snoozeService: (any SnoozeService)? = nil,
        contacts: (any ContactsProviding)? = nil, iconFetcher: DomainIconFetcher? = nil,
        logoRecords: (any CompanyLogoRecords)? = nil,
        isOnline: @escaping @Sendable () async -> Bool = NetworkMonitor.isUp
    ) -> MailModel {
        let log = Logger(subsystem: "dev.kylejs.pillar", category: "mail")
        // A store that can't be opened leaves the app working from memory until the next launch.
        let store = storeURL.flatMap { try? MailStore(url: $0) } ?? {
            log.error("couldn't open the store; using memory")
            return try! MailStore.inMemory(isUnavailableFallback: true)
        }()
        // A folder that can't be made leaves the part bytes in a temporary one until the next launch.
        let attachments = (try? AttachmentCaches.live(store: store, client: client, folder: attachmentsFolder)) ?? {
            log.error("couldn't make the attachments folder; using a temporary one")
            return try! AttachmentCaches.live(
                store: store, client: client,
                folder: FileManager.default.temporaryDirectory.appending(path: "PillarAttachments-\(UUID())"))
        }()
        // Mail stored before the search index existed is indexed now, in the background, never on the main thread
        // at launch (PILLAR-149). Search finds what is indexed so far meanwhile.
        Task.detached(priority: .utility) {
            do { try await store.fillSearchIndex() } catch { log.error("couldn't fill the search index: \(error)") }
        }
        // Likewise the recipient index for compose's suggestions (decision 0093), which answers from what is filled so
        // far meanwhile.
        Task.detached(priority: .utility) {
            do { try await store.fillRecipientIndex() } catch {
                log.error("couldn't fill the recipient index: \(error)")
            }
        }
        // A draft folder that can't be made is like the attachments folder: the draft then lasts until the system
        // empties the temporary one.
        let draftURL = draftURL ?? FileManager.default.temporaryDirectory.appending(path: "Draft.json")
        let imagesFolder = attachmentsFolder?.deletingLastPathComponent().appending(path: "RemoteImages")
            ?? (try? RemoteImageCache.defaultFolder())
        let iconsFolder = imagesFolder?.deletingLastPathComponent()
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
            remoteImageCache: imagesFolder.map { RemoteImageCache(folder: $0) }, contacts: contacts,
            domainIcons: icons)
    }

    #if DEBUG
    /// The fake Gmail's mode the arguments name, or `fixture`.
    static func fakeGmailMode(in arguments: [String]) -> FakeGmailServer.Mode {
        value(of: fakeGmailArgument, in: arguments).flatMap(FakeGmailServer.Mode.init(rawValue:)) ?? .fixture
    }

    /// The fake-data mode's folder for its store, part bytes and draft, emptied unless `keep`.
    private static func fakeFolder(keep: Bool) -> URL? {
        guard let folder = try? FileManager.default
            .url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appending(path: "PillarFake", directoryHint: .isDirectory) else { return nil }
        if !keep { try? FileManager.default.removeItem(at: folder) }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// The value of the last argument with this prefix.
    static func value(of prefix: String, in arguments: [String]) -> String? {
        arguments.last { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }
    }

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
