# 0177. Two of `PillarRoot`'s functions are public for the apps' hosted tests, in Debug builds only

- **Date:** 2026-12-29
- **Source:** Orca task PILLAR-269, which moves the app's wiring into `PillarRoot`, and the first review of its pull request, #288. The choice is the task author's, not Kyle's. Fills in choice 5 of [0149](0149-the-service-client-and-sign-in-are-three-modules.md), "nothing is public for a test", as [0158](0158-a-modules-debug-only-text-fixtures-are-raw-strings-in-swift-files.md) did for the fake Gmail.

**Context.** The hosted tests in `ios/PillarTests` draw the app's views on the mail and the session a launch builds. While the wiring was in the app target, `@testable import Pillar` reached it. `@testable import` of a module stays in that module's own tests (0149).

**Choice.** What the apps call is public. For their tests, two more are, and both are inside `#if DEBUG`, so neither is public in Release:

- **`AppEnvironment.mail(in:...)`** builds the mail a launch on the real Gmail builds, with its files in the test's folder and the test's own Gmail client, contacts and icon sites. A double would repeat the wiring under test: the store, the sync, the caches and the icons, each connected to the others. The copy could then drift from what the app runs.
- **`AppSession.init(auth:)`** puts a test's own sign-in in a session. The app's network monitor takes an `AppSession`, and the Gmail client takes its tokens from one, so a double wouldn't do. In Release the initializer is internal: an app gets its session from `AppRoot`.

Anything else a hosted test needs, it builds from the modules' public fakes. A test's sign-in is an `AuthModel` on `FakeGoogleSignInClient`, `InMemorySecretStore` and `FakeMailServiceClient`, so the function behind `--pillar-fake-auth` is private.

**Alternatives.** `package` access: the app targets are outside the package. Launch every such test through `AppRoot`: its fakes come from launch arguments, so a test couldn't pass a Gmail or an icon site of its own.

**Reopen if (proposed).** The views these tests draw move into modules, whose own tests can then use `@testable import`.
