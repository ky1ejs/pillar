# 0163. The hosted unit tests stay one at a time on CI's VM

- **Date:** 2026-12-29
- **Source:** Task PILLAR-346. Kyle, in the session on 2026-12-28: "I don't see any reason why now that we have Mac Studio cache for Pillar builds, no UI tests and modules that can be tested on macOS, CI should be below 6 mins", and later that day, "it seems like tests are getting gradually slower. mainly the unit test one, which is now gone above 12 minutes." The task's criterion 2 names workers for the hosted bundle as one way to cut its time. This record is what came of trying them.

**Context.** On the Mac Studio's VM (6 cores, 8 GB, an iPhone Duo on iOS 27.1, no slimming), `PillarTests` runs one test at a time. In main's newest `test-ios` jobs before this record (161791718006, 161912777814, 161917882330, 161945021177, 161977331143, 162101882883) the suites' times summed to the bundle's wall time to within 2 s, and the hosted phase took 396 to 481 s. Xcode turns Swift Testing's parallelization on only with parallel testing. On a simulator, parallel testing runs the bundle on a clone of the simulator, which xcodebuild makes and boots.

Locally, on the Mac Studio's host (18 cores, an iPhone 18 Pro on iOS 27.0, slimmed by simslim's watch agent, which slims every simulator it boots, clones included), on the build at `3826419`. Each run was timed from the result bundle's action log ("Launch PillarTests", the test host's own run):

| Tests at once | Clones | Test host's run | Result |
|---|---|---|---|
| 1 (main) | none | 336 s | 499 passed |
| No cap | 1 | 194 s, then a second launch of 177 s after the host stopped | 6 failed, on their own waits and time limits |
| 2 (capped with `SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH`) | 1 | 259 s | 499 passed |
| 3 | 1 | 250 s | 499 passed |

Pull request #264 then ran the unit tests two at a time on CI, in run 52410349335, job 162120651537 (00:11 to 00:27 UTC, 2026-12-29). The unit phase took 728 s and failed, against 481 s in main's job 162101882883 one at a time:

- The clone booted inside the unit phase, so the first 200 s of tests ran during its first boot: wallpaper poster extensions at about 95% each, widget extensions, STExtractionService and amsengagementd. Load reached 238, with 105 MB of swap. On main that start-up work lands mostly in the separate boot before the tests.
- `RecipientAvatarTests/aHeldLogoComesBeforeTheIconAndAfterThePhoto()` failed at its 60 s limit. XCTest's stackshot shows the test host's threads "blocked by turnstile waiting for SimMetalHost", the simulator's GPU process, which the poster extensions were using. xcodebuild then ended that test host and started another for the rest.
- After the last result at 00:21:40, xcodebuild relayed no result from the clone for 330 s. The script's allowance (0154), which on a clone counted from the last result, stopped the run at 300 s. After the stop xcodebuild printed 92 results that had finished in that time: 80 of `MailWebPageTests`, 331 s of test time, and 12 of `MailModelTests`. Nothing had hung. The results came late.
- The WebKit tests ran 2.5 to 7 times slower than one at a time: `remoteContentIsBlocked` 9.4 s against 3.8, `aLongOpenMailRegainsItsReloadBudget` 16.0 against 4.3, and `linksTakeTheAppsTintUnlessTheMailColoursThem` 3.4 against 0.49. `MailWebPageTests` took 447 s of test time against 176 s. They stayed slow in the last five minutes too, at a load of 5 to 12, with one `com.apple.WebKit.WebContent` process at 94 to 100% throughout. The log doesn't show why.
- The result bundle had 498 tests, 497 passed and 1 failed. `MailModelTests/openingAnyOtherMailRecordsNothing()` has no result.

**Choice.** `scripts/test-ios` runs the hosted unit tests one at a time, on the simulator it boots, as before #264. There is no setting for a width. The UI tests are unchanged (0101).

**Why.**

- On the VM, two at a time was slower than one, and it failed a test that passes alone. The local gain came from a host with three times the cores and a slimmed simulator, which CI's VM doesn't have.
- No change in reach could be shown to hold without spending Studio runs on guesses:
  - A longer allowance on a clone would only hide xcodebuild holding results back.
  - Booting the simulator first and cloning it after adds a boot of 40 to 60 s, and doesn't explain the slow WebKit tests at low load.
- Every hosted test that sets the fake Gmail server's process-wide mode is in `MailModelTests`, which is `.serialized`. So the one piece of shared state that is known to matter wasn't the cause. What two tests at once do share is the simulator's rendering: one GPU process for WebKit and the app, and the main actor. That fits the stackshot and the slow WebKit tests, but isn't proved.

**Alternatives.**

- Two at a time on a clone, as #264 first did: measured above.
- Two simulators, each running half the bundle by `-only-testing`: two first boots side by side, which 0153 found slows both, and two simulators in 8 GB.
- Shortening `MailWebPageTests`' own waits: most prove that nothing loads within a time, which a shorter time weakens, and the file moves with PILLAR-272.

**Reopen if.** CI's runner gets a simulator slimmed as the host's are, or more cores and memory; or a run shows what the WebContent process at 100% was doing, so that the WebKit suites can be kept apart from each other.
