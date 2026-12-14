# Pillar: guidance for agents

Pillar is Kyle's own Gmail client: a homelab mail service in Go and an iOS app. The design is in `FOUNDING.md`. Read it before changing behaviour.

## Layout

- `api/`: `openapi.yaml`, the one definition of the API between the app and the service (decision 0036), with the settings and pinned version of the generator that makes the service's code from it (`api/go/`, `api/go.mod`, which also pins the dead code checker `deadcode`), the settings of the one that makes the app's client (`api/swift/`, decision 0040) and the document's tests.
- `service/`: the mail service, in Go. Its `go.mod` and `Dockerfile` live there.
- `ios/`: the iOS app, generated with XcodeGen from its spec. `ios/fastlane/` holds the signing lanes (decision 0031). `ios/Tools/OpenAPIGenerator/` pins swift-openapi-generator, which `scripts/generate-api` runs; the app's client it generates is in `ios/Pillar/Service/Generated/`.
- `scripts/`: scripts that CI and agents both run. `scripts/engineering/` holds the repo checks.
- `.github/`: workflows, Dependabot config and the scripts the workflows run.
- `docs/approvals.md`: how pull requests into `main` are approved.
- `docs/testflight.md`: how main reaches TestFlight, and the secrets that needs.

## Setup and build

- Setup: there's no setup script. The scripts below need these tools on `PATH`: Go for the service, at the release `service/go.mod`'s `toolchain` line names; Xcode at the version in `.xcode-version`, with `xcodebuild`, `xcrun` and `jq` for the app; `node` for the review gate's tests, `openssl` for `scripts/test-testflight`, and any `ruby` for the signing lanes' tests. On CI (`CI=true`), or with `PILLAR_FETCH_XCODEGEN=1`, `scripts/generate-ios-project` (which `scripts/test-ios` and `scripts/testflight` run) always fetches its pinned XcodeGen into `ios/build/` and checks its SHA-256. Otherwise it uses the `xcodegen` on `PATH`, and stops if there is none. `scripts/dead-code ios` fetches its pinned Periphery the same way, on CI or with `PILLAR_FETCH_PERIPHERY=1`, and also whenever the `periphery` on `PATH` is another release or missing.
- Ruby and fastlane, only for `scripts/testflight upload` and the signing lanes: Ruby is pinned in `.tool-versions` and the gems in `Gemfile.lock`. Install them inside the checkout with `mise install`, then `bundle config set --local path vendor/bundle` and `bundle install`, and run fastlane with `bundle exec` from `ios/`. Never install a gem globally. `docs/testflight.md` has the lanes.
- Build the service: `scripts/build` (`nix shell nixpkgs#go -c scripts/build` on the mac studio). The app has no build-only script: `scripts/test-ios` builds it as part of its test run.
- Generate the API code: after changing `api/openapi.yaml`, run `scripts/generate-api` on a Mac (`nix shell nixpkgs#go -c scripts/generate-api` on the mac studio) and commit what it writes: the service's `.gen.go` files and the app's `ios/Pillar/Service/Generated/` with its `generated.sha256`. It needs Go and Xcode's `swift`; `scripts/generate-api go` or `swift` runs one side. Never edit generated code by hand. `docs/service.md`, "Endpoints", says what it generates.

## Test commands

Run these before opening a pull request. Each must exit 0 once the folder it works on exists. CI skips a job until its folder exists, so run the service command once `service/` exists, and the app command and `check-apple-project.sh` once `ios/` exists (`scripts/test-ios` is written along with the app). Until then those commands fail by design; that is not a failure of your change.

- Service: `scripts/test-service` (`scripts/generate-api --check go`, the document's tests in `api/`, then go build, go vet, go test -race). On the mac studio Go is not on `PATH`, so run `nix shell nixpkgs#go -c scripts/test-service`.
- App: `scripts/test-ios` (`scripts/generate-api --check-hashes`, which checks the app's generated code against the hashes beside it without building the generator, then the tests). After the tests it runs `scripts/check-ios-launch`, which installs and launches the Release build on the same simulator, as TestFlight's build starts on a phone. `nix shell nixpkgs#go -c scripts/generate-api --check` regenerates both sides into a scratch folder and compares, on a Mac.
- Workflow scripts: `scripts/test-scripts`. It runs the review gate's `node --test` file, the tests of the scripts the workflows run (`scripts/test-testflight`, `scripts/test-test-ios`, `scripts/test-ci-changed`, `scripts/test-generate-api`, `scripts/test-dead-code`, `scripts/test-check-lfs`), the signing lanes' Ruby tests (any `ruby`), the Git LFS check and two checks of the app's pins and arguments. `scripts/test-testflight` needs `openssl`. `scripts/test-dead-code` needs Go, and `scripts/test-test-ios`, the pin check and the argument check need `jq`. Without either it prints a `skipped:` line and still exits 0, so read the output before trusting a pass; with `CI` set, a missing `jq` fails it. The script's header comment has the full list.
- Swift packages: `ios/Package.resolved` pins every package, and `scripts/test-ios` builds only from it. After changing a package in `ios/project.yml`, run `scripts/test-ios --update-packages` and commit the file with the change.
- Dead code: `scripts/dead-code` fails on unused code, with one checker per platform; with no argument it runs both. Delete what it finds; silence a finding only where the code is used in a way the checker can't see, with the reason beside it.
  - `scripts/dead-code service` (`nix shell nixpkgs#go -c scripts/dead-code service` on the mac studio): Go's `deadcode`, which reports functions no program or test reaches (decision 0043). CI's `dead-code-service` job runs it.
  - `scripts/dead-code ios`: Periphery over the app, PillarStore and PillarSync, on the index store of a Release build it makes in `ios/build/DeadCode` (decision 0046). It needs Xcode and no simulator. The tests aren't scanned, so code only tests use is reported: delete it, move it into the tests, or wrap a hook a test needs in `#if DEBUG`, as for code only `#Preview` blocks or the Debug-only fakes use. `ios/.periphery.yml` has the config and says when `// periphery:ignore` is right. Don't run `periphery scan` by hand: it builds Debug and reports the `#if DEBUG` code. CI's `dead-code-ios` job runs it.
- Repo checks: `bash scripts/engineering/check-actions-pinned.sh`, `bash scripts/engineering/check-apple-project.sh` and `bash scripts/engineering/check-lfs.sh`.

CI runs a target's tests only when the change touches it (decision 0038). `scripts/ci-changed BASE HEAD` prints the targets (`service`, `ios`) a change selects, and its `targets_for` function is the one place the mapping lives: `api/` and other shared inputs select both, docs select neither, and a change it can't work out selects both. `test-service`, `test-ios`, `build-image`, `dead-code-service` and `dead-code-ios` still report on every pull request and skip with a notice when their target isn't selected; `apple-project` runs on every change, since it reads files across the repo. When you add a file a target's tests depend on outside its folder, add it to the mapping. A new file under `scripts/` that the mapping doesn't name selects every target until you map it (decision 0042); map it to a target, or to none if only `scripts/test-scripts` exercises it. `scripts/ci-changed "$(git merge-base origin/main HEAD)" HEAD` shows what CI will select for your branch's own changes (with `origin/main` as the base, a branch behind main selects both).

## Rules

- The repo is public. Code, fixtures, pull requests, logs and screenshots carry no real mail, token, key, address or account detail. Fixtures use made-up people on `example.com`.
- Tests use fakes and never touch a real mailbox.
- Bug report screenshots can carry mail (decisions 0041 and 0047). In the app, a view that shows mail uses `redactedMail()`, and a sheet over mail sets `mailIsCovered` while it is up, as `MainView` does for Settings with `onSheetCovering` (`ios/Pillar/Reporting/MailRedaction.swift`); 0047 has the limits.
- Every outbound call of the service goes through the egress allow list. Changing the list beyond the hosts in `FOUNDING.md` needs Kyle's yes.
- OAuth scopes are no wider than `gmail.modify`.
- Approved dependencies: GRDB, GoogleSignIn-iOS, Bugger 2.0.0 and XcodeGen for the app; fastlane, with Ruby and Bundler, for the app's signing (decisions 0032, 0033); Go's standard library and modernc.org/sqlite for the service; oapi-codegen, a build-time tool pinned in `api/go.mod`, and its runtime module `github.com/oapi-codegen/runtime` only once the generated code needs it, for the API (decision 0036); Go's `deadcode` (`golang.org/x/tools/cmd/deadcode`), a check-time tool pinned in `api/go.mod`, and Periphery (the `agoodkind/periphery` fork), a check-time tool pinned by release and SHA-256 in `scripts/dead-code`, for the dead code checks (decisions 0043, 0046). Apple's swift-openapi-generator (a build-time tool pinned in `ios/Tools/OpenAPIGenerator/`), swift-openapi-runtime and swift-openapi-urlsession, with what they depend on, for the app's client from the same document (Kyle at intake, 2026-12-13, quoted in decision 0036; decision 0040). Any other dependency needs Kyle's yes.
- Do not edit workflows under `.github/workflows` without Kyle's yes, recorded in a decision record that names the workflow and the change (0038 is one: target selection in `ci.yml` and `image.yml`'s `build-image`). Never edit the gate workflows `review-gate.yml` and `pr-events.yml`. Scripts in `scripts/` and `.github/dependabot.yml` may be edited.
- No mail content in pushes, logs, pull requests or screenshots.
- Git LFS: video, audio and any binary file of 512 KiB or more go in LFS; `scripts/engineering/check-lfs.sh` fails CI's `git-lfs` check otherwise (decisions 0034, 0037). Run `git lfs install` once before committing one.
- Decisions: settled choices, with their reasons, are records in `docs/decisions/`. Read its `README.md` index and open the records your task touches. Record a new lasting choice there. A changed decision gets a new record that supersedes the old one, and the old record stays as it is; the index notes which record supersedes it.
- Labels: pull requests are labelled by area (`ios`, `service`, `ci`) from the paths they change, by `.github/labeler.yml`; this takes effect only once the `pr-events.yml` and `pr-labels.yml` workflows are on main. A new top-level platform or service needs a label created and an entry in `.github/labeler.yml`.
- Engineering rules: before any engineering work in this repo, or a pull request review, read the `engineering` skill's index and the areas your task touches; the index says when each area applies. If that skill isn't installed, read https://raw.githubusercontent.com/ky1ejs/kstack/main/plugins/engineering/skills/engineering/SKILL.md and the area files beside it.

## Pull requests

- Merge with merge commits.
- `main` needs one approval and the required checks; `docs/approvals.md` says how approval works.
- Keep this file agent-agnostic: describe what to do, not which tool reads it.
