# 0140. The modules are static libraries, GRDB is one embedded framework, and `ios/Package.resolved` pins both the project and the package

- **Date:** 2026-12-27
- **Source:** Orca task PILLAR-263, whose criteria ask how the shipped app holds one copy of GRDB and how the pins fit together. Choices 1 to 3 are the task author's, not Kyle's. Choice 4, the exception to 0065, is his (PILLAR-D139). He approved the package itself in [0126](0126-the-apps-code-lives-in-one-local-swift-package-of-13-modules.md), which this fills in. Extends [0065](0065-ios-warnings-fail-the-test-run.md) and [0026](0026-swift-packages-bumped-by-hand.md) to the package.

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

**Choice 3: what `scripts/test-modules` runs.** `swift build`, then each test bundle on its own, with `swiftpm-testing-helper`, the program `swift test` runs Swift Testing's tests with. The script loads into it the runtime checkers Xcode loads into the tests it runs: the Thread Performance Checker, the Main Thread Checker and the one that prints the system's log. `scripts/check-ios-warnings` reads the output, so a runtime warning in the modules' tests still fails the run (0065).

- `swift test` can't do this: the checkers set on it don't all reach the program that runs the tests.
- Nor can `xcodebuild test` on the package's scheme. In a session on the Mac Studio it ran one test bundle and then failed after 5 minutes with "The test runner hung before establishing connection".
- The helper is in Xcode's toolchain and isn't meant to be run by hand, so a new Xcode can break this. If the helper or a checker is missing, the run fails.
- The helper skips tests that use XCTest, so the script fails if a module's test imports it.

**Choice 4: one runtime warning doesn't fail the modules' tests. This one is Kyle's.** The report is a line of exactly this, from the Thread Performance Checker:

> Thread Performance Checker: Thread running at User-initiated quality-of-service class waiting on a thread without a QoS class specified (base priority 0). Investigate ways to avoid priority inversions

- **Kyle's answer.** 0065 says turning a warning off is his to approve, in a record that names it. PILLAR-D139 asked: "May the modules' tests print one kind of priority inversion report without failing on it, until its cause is found?" On 2026-12-27 he chose option A, "Yes: print that one report, and don't fail on it". His only words in the session were "we should be printing warnings, no? Otherwise how can they be fixed". Before he chose, he was told that the report also shows as a warning on GitHub, on the run's summary page, and that a follow-up task finds its cause.
- **How often.** With no code changed, `PillarSyncTests` gave it in 8 of 32 runs on the Mac Studio, 9 reports in all, so counting it would fail about one good run in four. Several came from the read in `SyncEngine.finishDeliveredArchives`; the others were in GRDB's async reads, where the backtrace shows no caller. The logs of 30 recent failed CI runs, whose tests ran on the simulator, hold no such report. Whether it is a real inversion or a false alarm isn't known.
- **What a run does with it.** `scripts/test-modules` prints each report with its backtrace, then says in one line how many there were and that they are allowed. On GitHub it adds one warning to the run's summary page. `scripts/check-ios-warnings` holds the exception, for the modules' tests only: the app's tests get none. Any other text on the line, or any other report in the run, still fails it.
- **What is lost.** While this stands, a real inversion the checker words this way doesn't fail a run. The inversions 0065 fixed are worded differently, "waiting on a lower QoS thread running at Default quality-of-service class": with that fix undone, 10 of 10 runs of `PillarStoreTests` reported them, and with it in place, 0 of 5 did.
- **What ends it.** PILLAR-336 finds the cause, fixes it if it is a real inversion, and removes the exception in a new record. If the exception has to stay, that is Kyle's decision again.

**Alternatives.** GRDB's static product, with one copy in the app's binary and nothing to embed: the app, two modules and the tests would each have to reach that copy, a later extension would carry its own, and the change would alter how the app has shipped since PILLAR-81 for no gain it needs. Dynamic modules (`type: .dynamic`): one more framework to embed for each of 13 modules. A committed `ios/Modules/Package.resolved`: a second file to bump, which could disagree with the first.

**Dependabot stays off for these packages (0026).** `ios/Modules/Package.swift` is a manifest it can read, but it would bump that file alone and not `ios/project.yml` or `ios/Package.resolved`, so every one of its pull requests would fail.

**Reopen if (proposed).** An extension links a module and its size or launch time matters; the app's launch time becomes a problem and the one framework is a measurable part of it; or `xcodebuild test` runs a package's tests on the Mac reliably, which would replace choice 3's helper. Choice 4 ends with PILLAR-336.
