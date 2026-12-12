# Pillar: guidance for agents

Pillar is Kyle's own Gmail client: a homelab mail service in Go and an iOS app. The design is in `FOUNDING.md`. Read it before changing behaviour.

## Layout

- `service/`: the mail service, in Go. Its `go.mod` and `Dockerfile` live there.
- `ios/`: the iOS app, generated with XcodeGen from its spec.
- `scripts/`: scripts that CI and agents both run. `scripts/engineering/` holds the repo checks.
- `.github/`: workflows, Dependabot config and the scripts the workflows run.
- `docs/approvals.md`: how pull requests into `main` are approved.

## Test commands

Run these before opening a pull request. Each must exit 0 once the folder it works on exists. CI skips a job until its folder exists, so run the service command once `service/` exists, and the app command and `check-apple-project.sh` once `ios/` exists (`scripts/test-ios` is written along with the app). Until then those commands fail by design; that is not a failure of your change.

- Service: `scripts/test-service` (go build, go vet, go test -race). On the mac studio Go is not on `PATH`, so run `nix shell nixpkgs#go -c scripts/test-service`.
- App: `scripts/test-ios`.
- Approval script: `scripts/test-scripts` (`node --test .github/scripts/auto-approve.test.cjs`).
- Repo checks: `bash scripts/engineering/check-actions-pinned.sh` and `bash scripts/engineering/check-apple-project.sh`.

## Rules

- The repo is public. Code, fixtures, pull requests, logs and screenshots carry no real mail, token, key, address or account detail. Fixtures use made-up people on `example.com`.
- Tests use fakes and never touch a real mailbox.
- Every outbound call of the service goes through the egress allow list. Changing the list beyond the hosts in `FOUNDING.md` needs Kyle's yes.
- OAuth scopes are no wider than `gmail.modify`.
- Approved dependencies: GRDB, GoogleSignIn-iOS, Bugger 2.0.0 and XcodeGen for the app; Go's standard library and modernc.org/sqlite for the service. Any other dependency needs Kyle's yes.
- Do not edit workflows under `.github/workflows`. Scripts in `scripts/` and `.github/dependabot.yml` may be edited.
- No mail content in pushes, logs, pull requests or screenshots.
- Decisions: settled choices, with their reasons, are records in `docs/decisions/`. Read its `README.md` index and open the records your task touches. Record a new lasting choice there. A changed decision gets a new record that supersedes the old one, and the old record stays as it is; the index notes which record supersedes it.
- Engineering rules: before you start a project, write or change code, add or upgrade a dependency, change CI, the build or a release, add or change a token or secret, add a platform service, or review a pull request, read the `engineering` skill's index and the areas your task touches. If that skill isn't installed, read https://raw.githubusercontent.com/ky1ejs/kstack/main/plugins/engineering/skills/engineering/SKILL.md and the area files beside it.

## Pull requests

- Merge with merge commits.
- `main` needs one approval and the required checks; `docs/approvals.md` says how approval works.
- Keep this file agent-agnostic: describe what to do, not which tool reads it.
