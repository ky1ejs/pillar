# 0126. The app's code lives in one local Swift package of 13 modules

- **Date:** 2026-12-27
- **Source:** Kyle's answer to Orca decision PILLAR-D110, option A, "The 13-module graph above", on 2026-12-27; he wrote no words of his own. His goal sentence, "making sure we boost modularity of Pillar as much as possible", is quoted in 0125. Builds on the `engineering` rules' `apple-modules.md`.

**Context.** The app target holds about 15,000 lines, and two framework targets, `PillarStore` and `PillarSync`, are declared in `ios/project.yml`. A Mac app that shares the iPhone app's code needs that code out of the app target. The rules say to put modules in one local Swift package split by kind, and warn that "a module per type adds a manifest entry, a test target and an access boundary to keep, for no target that wants it alone".

**Choice.** One local package, `ios/Modules/Package.swift`, with one library target and one library product per module, a `<Name>Tests` target beside each, and macOS and iOS at 27.0 in its `platforms`. `ios/project.yml` keeps only what ships: the two app targets and the iPhone app's own tests, each linking the products it needs. `PillarStore` and `PillarSync` become package targets. Every edge points down; the compiler and SwiftPM enforce each boundary.

D110 draws the layers and their arrows. The table gives each module its kind and what it may import: any module in a layer below its own, as D110 draws them, and no other feature when the module is a feature. A pull request that needs an import the layers allow names it in its description and adds it to the table. One they forbid reopens this decision.

| Module | Kind | May import |
|---|---|---|
| `PillarStore` | core: models and the GRDB store | no module |
| `PillarService` | core: the generated API client | no module (its `MailServiceClient` wrapper imports `PillarSync` today; PILLAR-264 drops that or adds it here) |
| `PillarSync` | core: Gmail client, sync, send, caches, the fake Gmail in `#if DEBUG` | `PillarStore` |
| `PillarAuth` | service: sign-in protocol and models | core |
| `PillarAuthLive` | service: Google SDK and keychain; linked by the app targets only | `PillarAuth`, core |
| `PillarContacts` | service: contacts access | `PillarStore` |
| `PillarUI` | shared UI: brand and the redaction seam (the Bugger half of `MailRedaction.swift` stays in the iPhone app target) | no module |
| `PillarAvatars` | shared UI: avatars and icons | core, `PillarContacts`, `PillarUI` |
| `MailWeb` | shared UI: HTML mail rendering | core, `PillarUI` |
| `MailFeature` | feature: inbox models, thread, search, snooze | any service, shared UI or core module |
| `ComposeFeature` | feature: compose, reply, recipients | any service, shared UI or core module |
| `AccountFeature` | feature: sign-in and settings screens (not the report-a-bug button, which needs Bugger) | any service, shared UI or core module |
| `PillarRoot` | root: session, wiring, fake-data mode | every module above except `PillarAuthLive` |

Rules that hold for every row, from D110: no feature imports another feature; core and service modules, except `PillarAuthLive` (3), import no UIKit or SwiftUI; a type two features use, such as `MessageText`, which compose's `ReplyRules` calls, sits in core, not in a feature; each module's tests run on the Mac with no simulator; only the app targets link `PillarAuthLive`. Also from the `engineering` rules: no shipping module imports a test helper, and only `PillarRoot` imports features.

**The rules this graph departs from, by `apple-modules.md`'s own words**

1. **App targets are "the composition roots", holding only wiring.** The screens only one platform has stay in that platform's app target: the iPhone's inbox with its swipes, its thread and compose views, and the Mac's own. Push and bug reporting stay in the iPhone app target too. Reason (D110): three other runs are changing those iPhone views now, and moving them later is cheap.
2. **Features hold "their screens and view models".** The three features hold the models and the views both apps share, not each platform's screens (1). `AuthModel` and `ComposeModel`, over 1,100 lines each, move whole; splitting them is a change in code, not in where it lives (D110).
3. **"Core and service protocol modules import no UI framework".** `PillarAuthLive` is a service and imports UIKit for the sign-in presenter (`GoogleSDKClient.swift`), which is an `NSWindow` on the Mac, so it holds per-platform code. Reason (proposed): the Google SDK takes a presenter, so the module that calls it can't avoid one.
4. **A service gets "a `<Name>Live` module with the implementation".** Only `PillarAuth` has one. `PillarContacts` holds its protocol, its live reader of Contacts and its fake in one module. Reason (proposed): the Contacts framework exists on both platforms, so the module builds and tests on the Mac.
5. **"Put one platform's own code in its own module, rather than `#if os(...)` branches through a shared one."** The graph has one `MailWeb` for both platforms (PILLAR-272, "building for both platforms"), so the web view's per-platform wrapper is a branch inside it, as is `PillarAvatars`' image type if it keeps `UIImage`. Reason (proposed): it stays to the wrapper, and the module is built for iOS and for macOS, so neither branch goes untested.
6. **"Start with a few modules."** Thirteen is more than a few. D110's reason: it is as far as the split goes while every module still has a target or a test that wants it alone, and it follows the layout the rules give for an iOS and a macOS app sharing features. Option C, about 25 modules, was not chosen.

Every other rule of `apple-modules.md` applies as written: `internal` by default, `package` for what other modules in the package need, no `@testable import` outside a module's own tests, resources from `Bundle.module`, previews in the feature on fakes inside `#if DEBUG`, module tests with no host app, and Periphery with `retain_public: false` over schemes that build every module.

**What the split leaves out, on purpose (D110).** No module per screen, and no `Testing` modules until two test targets share a helper. `PillarStore` and `PillarSync` aren't split further: nothing wants half of either yet, and M5's notification extension is the first target that might. `ios/` keeps its name: renaming it is one mechanical pull request for a quiet day, and the Mac target and the package live in it for now.

**How it is checked.** `scripts/test-modules` (PILLAR-263) runs the package's tests on the Mac. The `engineering` plugin's `check-swift-modules.sh` joins CI in PILLAR-285 (0128). Every later module move is reviewed against the table above.

**Reopen if.** A target wants part of a module and not the rest, such as M5's notification extension; a module's tests get slow enough that people avoid them; or a pull request needs an import D110's layers forbid.
