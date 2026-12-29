# 0165. A pull request's `test-ios` runs a module's tests only when its change can affect them, and main runs them all

- **Date:** 2026-12-29
- **Source:** Kyle, in the session on 2026-12-28: "Maybe we should consider not testing the libraries when they don't change." His answer A to PILLAR-D159 on 2026-12-29 asked for it, starting with the modules' tests. Task PILLAR-380. No workflow change: `scripts/ci-modules` (new), `scripts/test-modules`, one call in `scripts/test-ios`, the mapping in `scripts/ci-changed`, their tests and this record.
- **Changes:** nothing earlier. It narrows 0126's "the modules' tests run on every run of `scripts/test-ios`" for a pull request's run in CI. `scripts/test-mac`, and so the `test-mac` job, still runs every module's tests (0151).

**Context.** `scripts/test-modules` ran all eight test bundles of `ios/Modules` in every `test-ios` job: 104 s of tests after a 57 s build in main's job 162124296730 (Mac Studio, 2026-12-28). On a pull request that changed only the app, or one module at the top of the graph, most of those seconds tested code the change couldn't reach. `scripts/ci-changed` picks whole jobs by target and doesn't look inside `ios`.

How much a skip would save, from the last 100 merges to main that selected `ios` (#140 to #261, measured 2026-12-29). Each was checked against the graph of its own manifest. Only the newest 25 had the package. Of those, 8 changed no module and would skip every bundle, 4 would skip some, and 13 skip nothing: 9 touched the manifest or a script every module runs from, and 3 touched `PillarStore`, which every module depends on. In all it skips 858 of 2223 seconds of module tests (39%), a mean of 34 s a run, at each bundle's time in that job: `PillarStoreTests` 52.4 s, `PillarAvatarsTests` 33.6 s, `PillarSyncTests` 14.3 s, `MailFeatureTests` 2.5 s, the other four under a second together. The 25 come from the two days the Mac app goal spent moving code into modules, so module changes are over-represented. The 75 before them changed the app alone, and a change like that now skips all 104 s.

**Choice.**

- **The rule** (`scripts/ci-modules BASE HEAD`). A test target runs when the change touches a file in that target's folder, or in the folder of a target it depends on, directly or through others. Every test target runs when the change touches any of these:
  - the manifest `ios/Modules/Package.swift`, the pins `ios/Package.resolved` or the Xcode release `.xcode-version`;
  - a script that chooses, builds or runs the tests, or calls the one that does: `scripts/test-modules`, `scripts/ci-modules`, `scripts/check-ios-warnings` and `scripts/test-ios`;
  - the workflow and the choice of runner for the job: `ci.yml` and `mac-runner.yml`;
  - a file under `ios/Modules` in no target's folder.

  A file elsewhere, such as the app, docs or another script, changes no module. A rename counts its old name and its new one.
- **The graph comes from the package.** `swift package dump-package` describes the package as JSON: its targets, each one's folder (the default `Sources/<name>` or `Tests/<name>`, or its `path`), and the local targets it depends on or whose plugins it uses. So a new module, or a new dependency between modules, needs no edit to the script. Everything runs when the package depends on another package by a local path, whose files the diff can't place, or names a product of a package it doesn't declare. It also runs everything when the description can't be had (no `swift` or `jq`, a manifest that doesn't evaluate) and when the change can't be worked out (a base the clone lacks).
- **Only a pull request's `test-ios` narrows.** `scripts/test-ios` runs `scripts/test-modules --affected`, and the option narrows the run only when `GITHUB_EVENT_NAME` is `pull_request` and HEAD is a merge of two commits, which is the merge commit CI checks out. It compares that commit with its first parent, as `scripts/ci-targets` does (0144), so a commit main gained since the branch last merged it doesn't count. `actions/checkout` makes a clone one commit deep, so the parent is fetched by its ID, about 0.2 s against GitHub. A push to main, a scheduled run, a run by hand and any run off CI run every bundle. So does a fetch that fails, any exit of `scripts/ci-modules` but 0, or a name it prints that has no folder in `ios/Modules/Tests`. `scripts/test-mac` passes no option.
- **Everything is still built.** Only running a skipped bundle is left out. The build's warnings check (0065) reads every module's sources and tests, and it keeps the list of files to touch before the next build, which a partial build would shorten.
- **The log says what happened.** `scripts/ci-modules` gives one line per test target, either `PillarAvatarsTests runs: it builds from PillarAvatars, which changed` or `PillarStoreTests skipped: nothing it builds from changed (PillarStoreTests PillarStore)`, or a single `every module's tests run: <why>`. `scripts/test-modules` then lists what it ran and what it skipped.

**Why main still runs everything.** The engineering rules (`any-tech.md`, CI) have pushes to the default branch run every target, so a dependency the map misses is found on the next merge. `scripts/test-modules --affected` doesn't narrow on a push. `scripts/ci-tested` can still skip main's whole `test-ios` job when the pull request's run passed on the same tree (0107, 0147), and that run may have skipped modules. Every module's tests were still run on the merged tree's module code, and this record leaves `scripts/ci-tested` as it is:

- A skipped module's files, and those of everything it depends on, are the same as at the first parent, and `scripts/ci-tested` names `test-ios` only when that parent is the commit main was at before the push. That commit's modules were tested as they are, by main's own run or, the same way, by its pull request's.
- A pull request that touches `ios/Modules` selects `mac` too, and its `test-mac` job ran every module's tests on the same tree. On main that job either runs again, or is skipped because that run passed.
- So a merge never brings a module change that no run tested with every bundle. A run that reads the event is where a skip could leak onto main; the check for that stays in `scripts/ci-tested`.

Making main's `test-ios` run again whenever the pull request's run skipped a module would cost about 13 minutes of a Mac Studio slot per merge to save 34 s per pull request.

**What would extend it to the hosted bundle.** `PillarTests` is one bundle hosted in the app, so every test in it depends on the app target, and any change to `ios/Pillar` runs all of it. To skip part of it, the bundle would be split by feature along the modules: one hosted bundle per feature, each declared in `ios/project.yml` with only the modules it tests. `scripts/ci-modules` would map a bundle to its modules from that spec, as it maps a test target from the manifest, and run all of them for a change to the app's own code. That saves less than it seems. `build-for-testing` builds every bundle in the scheme (0153), so a skip saves run time only. Each bundle needs a host app launch on the simulator. Most hosted tests cover app code, which every bundle shares. What carries the saving is moving tests whose subject is a module's into that module's own test target, as the Mac app goal is doing (PILLAR-261); then this rule covers them. Nothing of the split is built here.

**Checked.**

- `scripts/test-ci-modules` uses a stand-in package: `Core` under `Net` under `UI`, with `Solo` beside them. On the Mac it is read by the real `swift package dump-package`; on CI's Linux runner a stand-in prints the same description. A change to the leaf `Solo` runs `SoloTests`, to `UI` runs `UITests`, to `Core` runs `CoreTests NetTests UITests`, and to `Net` runs `NetTests UITests`. A change to a test file only, or a new file in a test target's folder, runs that target. The app and docs run nothing. A file moved out of `Solo` runs `SoloTests`. The manifest, the pins, `.xcode-version` and each script of the rule run everything. So do a file in no target's folder, beside the manifest, or in a folder of a module the manifest dropped, a local path dependency, a manifest that doesn't evaluate, and a base the clone lacks. Adding `Solo`'s dependency on `Core` and a new module `Extra` on `UI` to the manifest makes a change to `Core` run `SoloTests` and `ExtraTests` too, with no edit to the script. The test also checks that `scripts/test-ios` passes `--affected` and `scripts/test-mac` doesn't.
- `scripts/test-test-modules`: `--affected` runs every bundle on no event, a push, a scheduled run and a run by hand. On a pull request it builds everything and runs only what the stand-in `scripts/ci-modules` names for the first parent and HEAD, which is none when it names none, and logs the rest as skipped. A failing test in a skipped bundle doesn't fail the run. Every bundle runs when `scripts/ci-modules` exits 3, 1 or 2, when it names a bundle with no folder, and when HEAD isn't a merge. In a one-commit-deep clone the parent is fetched, and when it can't be, every bundle runs.
- Run by hand on the merge of #255 (`beb0520`, PillarAvatars only), in a one-commit-deep clone with `GITHUB_EVENT_NAME=pull_request`: the parent was fetched, and only `PillarAvatarsTests` ran. The pull request's evidence has the times.

**What it gives up.**

- A module test that reads a file outside its target's folder, by `#filePath` or a relative path, would not be run by a change to that file. None does today: the tests read only their own resources and temporary files. A test that starts to must have that file's path added to `RUN_ALL`.
- A change to `scripts/test-ios` runs every module's tests, though most such changes don't touch how it calls `scripts/test-modules`: 3 of the 25 merges. Leaving it out would need a rule that reads the call, which isn't worth those seconds.
- The 57 s build of the modules still runs on a pull request that skips every bundle.
- What the runner holds outside the repo, such as the Studio's image, is invisible to the rule, as it is to `scripts/ci-changed`.

**Alternatives.**

- A list of modules and their dependencies in the script: it goes stale the first time a module moves, which the Mac app goal does daily, and a stale list skips wrongly.
- Reading `Package.swift` as text: the manifest is Swift, and a dependency written another way (a variable, as `grdb` is) would be missed.
- `swift package show-dependencies`: it lists packages, not targets.
- Making `scripts/test-modules` narrow by the event alone, without `--affected`: `scripts/test-mac` would narrow too, and then a module change would never be run in full on its pull request, which the argument above relies on.
- Skipping the modules' build when no bundle runs: about 57 s more. But the warnings check would lose the modules' compiler warnings for that run, and the list of files with warnings would lose its module entries.

**Reopen if.** A wrong skip reaches main. A module's test comes to read a file outside its target. `scripts/test-mac` comes to narrow too. Or the hosted bundle is split, and the rule should cover the new bundles.
