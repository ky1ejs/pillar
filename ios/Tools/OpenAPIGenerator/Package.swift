// swift-tools-version: 6.0
// Runs Apple's swift-openapi-generator as a command-line tool, at the exact version below, for scripts/generate-api
// (decision 0036 and 0040). It has no targets of its own: the script runs the generator's executable product with
// `swift run --only-use-versions-from-resolved-file`, so Package.resolved beside this file pins the generator's own
// dependencies too. The app never links this package.
//
// Bumped by hand, like the app's packages (decision 0026): change the version, run `swift package update` in this
// folder, then scripts/generate-api, and commit Package.resolved and the regenerated code together.
import PackageDescription

let package = Package(
    name: "OpenAPIGenerator",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(url: "https://github.com/apple/swift-openapi-generator", exact: "1.14.4"),
    ]
)
