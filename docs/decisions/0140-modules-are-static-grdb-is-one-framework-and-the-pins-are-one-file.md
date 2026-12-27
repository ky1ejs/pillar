# 0140. The modules are static libraries, GRDB is one embedded framework, and `ios/Package.resolved` pins both the project and the package

- **Date:** 2026-12-27
- **Source:** Orca task PILLAR-263, whose criteria ask how the shipped app holds one copy of GRDB and how the pins fit together. The choices are the task author's, not Kyle's; he approved the package itself in [0126](0126-the-apps-code-lives-in-one-local-swift-package-of-13-modules.md), which this fills in. Extends [0065](0065-ios-warnings-fail-the-test-run.md) and [0026](0026-swift-packages-bumped-by-hand.md) to the package.

**Context.** `PillarStore` and `PillarSync` were framework targets of `ios/project.yml`, and the app embedded them beside `GRDB-dynamic.framework`. As package products they are static unless asked otherwise. GRDB is used by both modules, by the app and by its hosted tests. A copy of GRDB too few crashed every installed build (PILLAR-81), and a copy too many gives its types and statics twice in one process.

**Choice 1: how things link.**

- Each module is a static library, SwiftPM's default and the `engineering` rules'. Its code is in the app's own binary.
- Everything that uses GRDB links its dynamic product, `GRDB-dynamic`: each module in `ios/Modules/Package.swift`, and the app and `PillarTests` in `ios/project.yml`. Only the app target embeds it. Never link the static product `GRDB` anywhere.
- `PillarTests` imports the modules and doesn't link them. It uses the app's copy, through `BUNDLE_LOADER`. Linking them there too gives no second copy, since Xcode then builds each shared product as a framework, but it makes the tests' app differ from the one that ships.
- Every module is compiled with `-application-extension`, as the `engineering` rules ask, so an extension can link any of them later.

The Release app holds one framework, `GRDB-dynamic`, where it held three. Its binary defines `PillarStore`'s and `PillarSync`'s types and none of GRDB's; GRDB's are all in the framework.

**Choice 2: one set of pins.** `ios/Package.resolved` is the only committed pin file for the app, its tests and the package.

- Xcode builds from it as before: the scripts copy it into the generated project and pass `-onlyUsePackageVersionsFromResolvedFile`.
- `scripts/test-modules` copies it into the package for the run, passes SwiftPM the same option (`--only-use-versions-from-resolved-file`) and deletes the copy. SwiftPM ignores the pins the package doesn't use. Git ignores the copy.
- `scripts/test-ios --update-packages` resolves the project, which includes the package, so it writes the pins of both. It deletes a `Package.resolved` left in the package first: while one is there, `xcodebuild -resolvePackageDependencies` writes none for the project (Xcode 27.1).
- A package both name, such as GRDB, has its exact version in both manifests. Two different versions don't resolve, and `scripts/test-scripts` checks each against the pin.

**Choice 3: what `scripts/test-modules` runs.** `swift build` and `swift test`, not `xcodebuild test`. In a session on the Mac Studio, `xcodebuild test` on the package's scheme ran one test bundle and then failed after 5 minutes with "The test runner hung before establishing connection". What is lost: the runtime warnings of 0065, which Xcode records in a result bundle, are no longer read for the modules' own tests. Compiler warnings are, and the app's tests still record the runtime warnings of module code they run.

**Alternatives.** GRDB's static product, with one copy in the app's binary and nothing to embed: the app, two modules and the tests would each have to reach that copy, a later extension would carry its own, and the change would alter how the app has shipped since PILLAR-81 for no gain it needs. Dynamic modules (`type: .dynamic`): one more framework to embed for each of 13 modules. A committed `ios/Modules/Package.resolved`: a second file to bump, which could disagree with the first.

**Dependabot stays off for these packages (0026).** `ios/Modules/Package.swift` is a manifest it can read, but it would bump that file alone and not `ios/project.yml` or `ios/Package.resolved`, so every one of its pull requests would fail.

**Reopen if (proposed).** An extension links a module and its size or launch time matters; the app's launch time becomes a problem and the one framework is a measurable part of it; or `xcodebuild test` runs a package's tests on the Mac reliably, which would bring the runtime warnings back.
