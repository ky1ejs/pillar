// swift-tools-version: 6.0
// Runs Apple's swift-openapi-generator as a command-line tool, at the exact version below, for scripts/generate-api
// (decision 0036 and 0040). It has no targets of its own: the script runs the generator's executable product with
// `swift run --only-use-versions-from-resolved-file`, so Package.resolved beside this file pins the generator's own
// dependencies too. The app never links this package.
//
// Dependabot proposes the bumps (decision 0040). After any bump, by Dependabot or by hand, run scripts/generate-api
// on a Mac and commit Package.resolved, the regenerated code and generated.sha256 on the same pull request.
import PackageDescription

let package = Package(
    name: "OpenAPIGenerator",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(url: "https://github.com/apple/swift-openapi-generator", exact: "1.14.4"),
    ]
)
