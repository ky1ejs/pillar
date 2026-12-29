# 0149. The service client and sign-in are three modules; the generated code stays inside one, and the app says where its secrets live

- **Date:** 2026-12-27
- **Source:** Orca task PILLAR-264, whose criteria name the three modules and what each holds. It asks this pull request to choose between dropping `PillarService`'s import of `PillarSync` and adding it to 0126's table. The choices below are the task author's, not Kyle's. Fills in [0126](0126-the-apps-code-lives-in-one-local-swift-package-of-13-modules.md), and changes where [0040](0040-app-client-generated-with-swift-openapi-generator.md) puts the app's generated client and which target links its runtime.

**Context.** The mail service's client, sign-in and the app's config were in the app target. The Mac app needs the same ones, with its own window to present Google's sheet from.

**Choice 1: `PillarService` imports `PillarSync`.** `HTTPMailServiceClient` also answers `SnoozeService`, a protocol `PillarSync` declares and its sync engine calls. The import is now in 0126's table. `PillarSync` never imports `PillarService`, so there is no cycle. Without the import, the conformance would sit in the app target, and in the Mac app's too, and the client's private helpers would have to be opened up for it.

**Choice 2: the generated code stays `internal`.** `scripts/generate-api` writes it to `ios/Modules/Sources/PillarService/Generated/`, and only `PillarService` links the OpenAPI runtime. The client's protocol is public, so what it returns has to be too: `ServiceAuthStatus` is now a type of the module's own, with the one field the app reads, in place of an alias for the generated one. Making the generator write `public` code would open every type and operation in the document to the app.

**Choice 3: `PillarAuthLive` is not extension-safe.** It is the only module compiled without `-application-extension`, and no extension may link it. GoogleSignIn 10.1.0 marks its sign-in and add-scopes calls `NS_EXTENSION_UNAVAILABLE`. `PillarService` and `PillarAuth` have the flag, and import no UIKit, AppKit, SwiftUI or GoogleSignIn.

**Choice 4: the app target says where its secrets live and what the sheet is presented from.**

- `keychainSecretStore(service:accessGroup:)` gets the iPhone app's values from `AppEnvironment`: the service `dev.kylejs.pillar.auth`, and no access group, so items stay in the app's default one. New items are readable after the first unlock, on this device only. These are what the app used before the move. Changing any of them signs out every installed build that updates, so tests pin them.
- `googleSignInClient(config:presenter:)` asks the app for a `UIViewController`, or an `NSWindow` on the Mac, each time a sheet is about to show. That type is the module's one `#if` between the platforms (0126, departures 3 and 5).
- Both functions return the protocol. The types behind them are internal.

**Choice 5: a fake's script is visible to the modules, not to the app.** What the app's fake-data mode calls on a fake is `public`. What only the modules' tests call is `package` or internal. The app's hosted tests that need more have doubles of their own, in `ios/PillarTests/SignInTestDoubles.swift`. So nothing is public for a test.

**Alternatives.** Moving `SnoozeService` to a core module below both: a new module, or a protocol about sync in `PillarStore`, for one import that makes no cycle. `@testable import` of the modules in `PillarTests`: it reaches past the boundary, and `apple-modules.md` keeps it to a module's own tests.

**Reopen if (proposed).** GoogleSignIn supports extensions and one needs to sign in; or an app target needs a type the generated code has.
