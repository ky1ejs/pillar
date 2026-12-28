# 0151. `scripts/test-mac` launches the Mac app itself to test it, under a bundle ID of its own, and one dead code scan reads both apps

- **Date:** 2026-12-28
- **Source:** Orca task PILLAR-270, which adds the Mac app target. The choices are the task author's, not Kyle's, but for the `ci.yml` changes, which are his yes in [0128](0128-three-workflows-change-for-the-mac-app.md) (PILLAR-D112). Fills in [0125](0125-a-native-mac-app-joins-pillar-on-shared-modules.md) and 0128. Extends [0046](0046-dead-code-check-ios.md) to the Mac app, and [0107](0107-main-skips-macos-jobs-its-pull-request-passed.md) and [0147](0147-main-skips-the-macos-jobs-after-a-merge-of-cis-own-files.md) to `test-mac`.

**Context.** 0125 asks for hosted tests, a launch check and captures for the Mac app, with no UI automation. Agents run them on the Mac Studio, beside other sessions, and CI runs them in its VM.

**Choice 1: the script launches the app with the tests in it, not `xcodebuild test`.** In a session on the Mac Studio, `xcodebuild test-without-building` on the `PillarMac` scheme took about two minutes to launch the app. The app then waited in XCTest's own code for a test configuration that never came, and no test had run five minutes later. 0140 records a similar hang with the modules' package. So `scripts/test-mac` builds with `build-for-testing`, then starts the built app with `libXCTestBundleInject.dylib` and the test bundle's path in its environment, as Xcode does, but with no test session. XCTest then says "Synthesizing a test configuration for the test bundle", runs the Swift Testing and XCTest tests, and ends the app with a status that says whether they passed. A run takes about a second.

- The runtime checkers are the ones `scripts/test-modules` loads, and `scripts/check-ios-warnings --app-tests-log` reads the output. The one report 0140 allows counts here, since its exception is for the modules' tests only.
- The app is the script's own child, so the script stops it by its process ID on success, failure and interruption.
- An app that quits before it has run a test exits 0, so the script also needs the line that says at least one test ran. Tests still running after 5 minutes are stopped and fail.
- The library isn't meant to be used by hand, so a new Xcode can break this. If it is missing, the app doesn't start and the run fails.
- The app is sandboxed and can't write into the checkout, so a test's captures come back through a file the script opened for it.

**Choice 2: tests build the app as `dev.kylejs.pillar.test-mac`.** The shipped bundle ID stays `dev.kylejs.pillar` (0127). macOS names a sandboxed app's container after its bundle ID, so under the shipped one a test on a Mac with Pillar installed would read and write its defaults, its window state and later its mail store. `PILLAR_MAC_BUNDLE_ID` in `ios/project.yml` holds the ID, and the script sets another. What stays behind is one container folder, which macOS doesn't let a script delete. Runs at the same time share it, so a test keeps its files in a temporary folder of its own. The keychain doesn't go by the bundle ID in the same way: a test uses a fake.

**Choice 3: the test builds have the hardened runtime off.** The project turns it on, as 0125 says. With it, an app loads only libraries signed by its own team, and an ad hoc signature names no team: the ad hoc Release app stopped at launch on GRDB's framework, "mapping process and mapped file (non-platform) have different Team IDs". So the launch check doesn't cover the hardened runtime. The first build signed for TestFlight does.

**Choice 4: one dead code scan over both apps.** `scripts/dead-code ios` builds the `Pillar` and `PillarMac` schemes in Release into one DerivedData folder, so one index store holds both, and Periphery reads it once. `ios` names the folder: there is no `mac` argument, since a scan of one app would report the module code only the other uses. The Mac app's Swift module is `PillarMac`, not `Pillar` as the product is, because Periphery knows a declaration by its module and name, and would take an unused `RootView` in one app for the other's.

**Choice 5: what selects the `mac` target.** 0128's paths, and also `ios/PillarMacTests/`, the scripts both test scripts run, and the API contract with its generator settings. The Mac app has no client of the service yet, but it will use the iPhone app's, from the modules (0126), and the `engineering` rules have a contract change test every client.

**How 0128's words fit today's `ci.yml`.** It changed between Kyle's yes and this record (0137, 0141, 0144, 0147).

- "Added to its loop and its fallback list": both are now in `scripts/ci-targets`, whose `TARGETS` gains `mac`. The workflow gains the output.
- "The same `if` as `test-ios`": that `if` now also skips a push whose pull request passed the job on the same tree (0107), so `test-mac` has it too, with its output `test-mac-tested` and its name in `scripts/ci-tested`. 0147's rules for `test-ios` hold for it: a merge that changes the job, the `runner` job or `mac-runner.yml` runs it, and only a pass on the Studio counts.
- "The same build cache steps, with its own cache key": since 0141 a Studio job uses the Studio's own caches, and `test-mac` does as `test-ios` does. Its own key is for GitHub's cache, elsewhere.

**The module tests run in both jobs for now.** 0128 has `test-ios` stop running them "once `test-mac` does". `test-ios` is a required check and `test-mac` isn't, so moving them at once would let a failed module test merge. 0128 also has Kyle add `test-mac` to main's required checks. He chose otherwise on 2026-12-28: CI ends with one status that stands for every job, so main's rules don't change with each new job. That status is `ci-complete` (PILLAR-356). `scripts/test-ios` drops the module tests once `ci-complete` is required and covers `test-mac`.

**Alternatives.** `swiftpm-testing-helper`, as for the modules: it has no app to host the tests. Turning on Automation Mode on the Studio: 0125 leaves it off, and it is for UI tests. A bundle ID for each checkout: each would leave a container folder that can't be deleted.

**Reopen if (proposed).** `xcodebuild test` runs a hosted Mac test reliably in a session on the Mac Studio; a new Xcode stops the injection from working; or two runs at once disturb each other through the shared container.
