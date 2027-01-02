// swift-tools-version: 6.0
import PackageDescription

// The app's modules (decision 0126, which has the graph and what each module may import). Each is one library target
// with one library product and a <Name>Tests target beside it. ios/project.yml declares only what ships and links the
// products it needs. scripts/test-modules builds the package and runs its tests on the Mac.
//
// Libraries are static, the package default, so a module's code is in the binary that links it. GRDB is the exception:
// every module and target that uses it links its dynamic product, which the app embeds once (decision 0140).

// Every module but PillarAuthLive is compiled as code an app extension may call, so a later extension can link any of
// them. The compiler then refuses an API extensions can't use, such as UIApplication.shared.
let extensionSafe: [SwiftSetting] = [.unsafeFlags(["-application-extension"])]

// The same version as ios/project.yml's, which the app target's own use of GRDB needs: the two must match, or the
// project doesn't resolve. ios/Package.resolved holds the pin.
let grdb: Target.Dependency = .product(name: "GRDB-dynamic", package: "GRDB.swift")
let openAPIRuntime: Target.Dependency = .product(name: "OpenAPIRuntime", package: "swift-openapi-runtime")
let openAPIURLSession: Target.Dependency = .product(name: "OpenAPIURLSession", package: "swift-openapi-urlsession")

let package = Package(
    name: "Modules",
    platforms: [.iOS("27.0"), .macOS("27.0")],
    products: [
        .library(name: "PillarStore", targets: ["PillarStore"]),
        .library(name: "PillarSync", targets: ["PillarSync"]),
        .library(name: "PillarContacts", targets: ["PillarContacts"]),
        .library(name: "PillarAvatars", targets: ["PillarAvatars"]),
        .library(name: "PillarService", targets: ["PillarService"]),
        .library(name: "PillarAuth", targets: ["PillarAuth"]),
        .library(name: "PillarAuthLive", targets: ["PillarAuthLive"]),
        .library(name: "MailWeb", targets: ["MailWeb"]),
        .library(name: "MailFeature", targets: ["MailFeature"]),
        .library(name: "ComposeFeature", targets: ["ComposeFeature"]),
        .library(name: "AccountFeature", targets: ["AccountFeature"]),
        .library(name: "PillarUI", targets: ["PillarUI"]),
        .library(name: "PillarRoot", targets: ["PillarRoot"]),
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift", exact: "7.12.1"),
        // Google Sign-In. Its own dependencies (AppAuth, GTMAppAuth, GTMSessionFetcher, AppCheck, GoogleUtilities) are
        // pinned by ios/Package.resolved.
        .package(url: "https://github.com/google/GoogleSignIn-iOS", exact: "10.1.0"),
        // The runtime and the URLSession transport of the mail service's client, which scripts/generate-api generates
        // from api/openapi.yaml into Sources/PillarService/Generated/ (decision 0040).
        .package(url: "https://github.com/apple/swift-openapi-runtime", exact: "1.13.4"),
        .package(url: "https://github.com/apple/swift-openapi-urlsession", exact: "1.4.0"),
    ],
    targets: [
        // The local mail store (threads, messages, labels, history id), which the app, the sync engine and later
        // extensions share. No UI and no network code.
        .target(name: "PillarStore", dependencies: [grdb], swiftSettings: extensionSafe),
        // They open in-memory and temporary databases.
        .testTarget(name: "PillarStoreTests", dependencies: ["PillarStore", grdb]),

        // The Gmail API client and the sync engine that writes the store and, in Debug builds, the fake Gmail. No UI. It
        // links GRDB because PillarStore's public API names GRDB types.
        .target(
            name: "PillarSync", dependencies: ["PillarStore", grdb], resources: [.copy("TrackerHosts.txt")],
            swiftSettings: extensionSafe),
        // Against a fake Gmail (a URLProtocol stub) and in-memory stores.
        .testTarget(name: "PillarSyncTests", dependencies: ["PillarSync", "PillarStore", "PillarSyncTesting", grdb]),
        // A server on the loopback, for the tests of this module and of PillarAvatars. Nothing that ships links it.
        .target(name: "PillarSyncTesting", dependencies: ["PillarSync"]),

        // Access to the system's Contacts: the protocol, the live reader and, in Debug builds, a fake. No UI.
        .target(name: "PillarContacts", dependencies: ["PillarStore"], swiftSettings: extensionSafe),
        .testTarget(name: "PillarContactsTests", dependencies: ["PillarContacts"]),

        // The avatars: contacts' photos, companies' logos and icons, and initials. The fake pictures of Debug builds are
        // in its code and PillarContacts', since a resource can't be left out of the Release app (decision 0150).
        .target(
            name: "PillarAvatars", dependencies: ["PillarStore", "PillarSync", "PillarContacts", "PillarUI"],
            resources: [.copy("PublicSuffixList.dat"), .copy("SharedMailboxDomains.txt")], swiftSettings: extensionSafe),
        // Tests/PillarAvatarsTests/Shared is also compiled into the app's own tests (ios/project.yml).
        .testTarget(
            name: "PillarAvatarsTests",
            dependencies: ["PillarAvatars", "PillarContacts", "PillarStore", "PillarSync", "PillarSyncTesting", grdb]),

        // The mail service's client, over the code generated from api/openapi.yaml, which stays internal to it. It uses
        // PillarSync for the snooze protocol the client also answers (decision 0149).
        .target(
            name: "PillarService",
            dependencies: ["PillarSync", openAPIRuntime, openAPIURLSession],
            // What scripts/generate-api's stale check reads, beside the generated code; not a resource.
            exclude: ["Generated/generated.sha256"],
            swiftSettings: extensionSafe),
        // Against a stub transport and a URLProtocol stub.
        .testTarget(name: "PillarServiceTests", dependencies: ["PillarService", openAPIRuntime, openAPIURLSession]),

        // Sign-in: its model, its config, and the protocols of what it runs on. No UI, no Google SDK and no Keychain.
        .target(name: "PillarAuth", dependencies: ["PillarService", "PillarSync"], swiftSettings: extensionSafe),
        // On the fakes, with secrets in memory.
        .testTarget(name: "PillarAuthTests", dependencies: ["PillarAuth", "PillarService", "PillarSync"]),

        // What sign-in runs on in a shipped app: Google's SDK, the Keychain and the network's state. Only app targets
        // link it. Not extension-safe: the SDK's sign-in calls are marked unavailable in extensions.
        .target(
            name: "PillarAuthLive",
            dependencies: ["PillarAuth", .product(name: "GoogleSignIn", package: "GoogleSignIn-iOS")]),
        // The SDK's constants and the Keychain queries as values: no test calls the SDK or the Keychain.
        .testTarget(name: "PillarAuthLiveTests", dependencies: ["PillarAuthLive", "PillarAuth"]),

        // A mail's web view, for both platforms: what it may load and run (the policy, the rule list, the scripts), which of
        // its remote images load, its size, and the pages kept of the mails read last. What only one platform has is in
        // MailWebView+iOS.swift and MailWebView+macOS.swift.
        .target(name: "MailWeb", dependencies: ["PillarStore", "PillarSync"], swiftSettings: extensionSafe),
        // Tests/MailWebTests/Page, which loads mails in WebKit, is also compiled into the app's own tests, to run on the
        // iPhone's WebKit too (ios/project.yml).
        .testTarget(name: "MailWebTests", dependencies: ["MailWeb", "PillarStore", "PillarSync", grdb]),

        // The models behind the inbox, a thread, search and snoozed mail, and the views both apps show as they are: a
        // conversation's row, a search's results and a conversation's menu. No other feature: compose reaches the mail
        // through the hooks the app target sets (MailModel.setComposeHooks).
        .target(
            name: "MailFeature",
            dependencies: [
                "PillarStore", "PillarSync", "PillarContacts", "PillarAuth", "PillarAvatars", "PillarUI", grdb,
            ],
            swiftSettings: extensionSafe),
        // Tests/MailFeatureTests/Shared is also compiled into the app's own tests (ios/project.yml).
        .testTarget(
            name: "MailFeatureTests",
            dependencies: [
                "MailFeature", "PillarStore", "PillarSync", "PillarContacts", "PillarService", "PillarAuth",
                "PillarAvatars", "PillarUI", grdb,
            ]),

        // The models behind compose, a reply, a forward and a `mailto:` link, and the views both apps show as they are:
        // the recipient chips, the suggestions under them and an attachment's preview. No other feature: the app target
        // hands ComposeOpener the mail's services, and the mail its hooks. It links GRDB for the send-as list's
        // observation.
        .target(
            name: "ComposeFeature",
            dependencies: ["PillarStore", "PillarSync", "PillarContacts", "PillarAvatars", "PillarUI", grdb],
            swiftSettings: extensionSafe),
        // Tests/ComposeFeatureTests/Shared is also compiled into the app's own tests (ios/project.yml).
        .testTarget(
            name: "ComposeFeatureTests",
            dependencies: ["ComposeFeature", "PillarStore", "PillarSync", "PillarContacts", "PillarUI", grdb]),

        // The screens of the account both apps show: the sign-in screen, and the sections of Settings about the account, the
        // mail service, contacts' photos and signing out. Each app puts the sections in a Settings screen of its own.
        .target(
            name: "AccountFeature", dependencies: ["PillarAuth", "PillarAvatars", "PillarContacts", "PillarUI"],
            swiftSettings: extensionSafe),
        // What the views are named and say. ios/PillarMacTests shows them, in the Mac app.
        .testTarget(name: "AccountFeatureTests", dependencies: ["AccountFeature", "PillarAuth"]),

        // The brand both apps share: colours, the pillar box and its splash, and the seam through which an app blacks
        // out mail in a bug report's screenshot (`redactedMail()`). SwiftUI only, so it builds for macOS and iOS. Its
        // colours and the wordmark are the module's own asset catalogue, loaded with `bundle: .module`.
        .target(name: "PillarUI", resources: [.process("Resources")], swiftSettings: extensionSafe),
        // Its name isn't PillarUITests, which is the app's UI test bundle in ios/project.yml.
        .testTarget(name: "PillarUIModuleTests", dependencies: ["PillarUI"]),

        // What builds an app: the session, the mail model and the fake-data mode. The one module that may depend on
        // features (scripts/engineering/check-swift-modules.sh). An app target passes in what is its platform's.
        .target(
            name: "PillarRoot",
            dependencies: [
                "PillarStore", "PillarSync", "PillarContacts", "PillarAvatars", "PillarService", "PillarAuth", "MailFeature",
            ],
            swiftSettings: extensionSafe),
        // On the fakes and in temporary folders. Tests/PillarRootTests/Shared is also compiled into the app's own tests
        // (ios/project.yml).
        .testTarget(
            name: "PillarRootTests",
            dependencies: ["PillarRoot", "PillarStore", "PillarSync", "PillarAuth", "PillarService", "MailFeature"]),
    ],
    // Swift 6 brings complete strict concurrency checking, which ios/project.yml sets for the app's own targets.
    swiftLanguageModes: [.v6]
)
