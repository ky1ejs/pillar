// swift-tools-version: 6.0
import PackageDescription

// The app's modules (decision 0126, which has the graph and what each module may import). Each is one library target
// with one library product and a <Name>Tests target beside it. ios/project.yml declares only what ships and links the
// products it needs. scripts/test-modules builds the package and runs its tests on the Mac.
//
// Libraries are static, the package default, so a module's code is in the binary that links it. GRDB is the exception:
// every module and target that uses it links its dynamic product, which the app embeds once (decision 0140).

// Every module is compiled as code an app extension may call, so a later extension can link any of them. The compiler
// then refuses an API extensions can't use, such as UIApplication.shared.
let extensionSafe: [SwiftSetting] = [.unsafeFlags(["-application-extension"])]

// The same version as ios/project.yml's, which the app target's own use of GRDB needs: the two must match, or the
// project doesn't resolve. ios/Package.resolved holds the pin.
let grdb: Target.Dependency = .product(name: "GRDB-dynamic", package: "GRDB.swift")

let package = Package(
    name: "Modules",
    platforms: [.iOS("27.0"), .macOS("27.0")],
    products: [
        .library(name: "PillarStore", targets: ["PillarStore"]),
        .library(name: "PillarSync", targets: ["PillarSync"]),
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift", exact: "7.12.1"),
    ],
    targets: [
        // The local mail store (threads, messages, labels, history id), which the app, the sync engine and later
        // extensions share. No UI and no network code.
        .target(name: "PillarStore", dependencies: [grdb], swiftSettings: extensionSafe),
        // They open in-memory and temporary databases.
        .testTarget(name: "PillarStoreTests", dependencies: ["PillarStore", grdb]),

        // The Gmail API client and the sync engine that writes the store. No UI. It links GRDB because PillarStore's
        // public API names GRDB types.
        .target(name: "PillarSync", dependencies: ["PillarStore", grdb], swiftSettings: extensionSafe),
        // Against a fake Gmail (a URLProtocol stub) and in-memory stores.
        .testTarget(name: "PillarSyncTests", dependencies: ["PillarSync", "PillarStore", grdb]),
    ],
    // Swift 6 brings complete strict concurrency checking, which ios/project.yml sets for the app's own targets.
    swiftLanguageModes: [.v6]
)
