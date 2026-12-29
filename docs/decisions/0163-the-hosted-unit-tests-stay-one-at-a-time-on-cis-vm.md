# 0163. The hosted unit tests stay one at a time on CI's VM

- **Date:** 2026-12-29
- **Source:** Task PILLAR-346, and Kyle's answer A to PILLAR-D159 (2026-12-29). Kyle, in the session on 2026-12-28: "I don't see any reason why now that we have Mac Studio cache for Pillar builds, no UI tests and modules that can be tested on macOS, CI should be below 6 mins", and later that day, "it seems like tests are getting gradually slower. mainly the unit test one, which is now gone above 12 minutes." The task's criterion 2 named workers for the hosted bundle as one way to cut its time. This record is what came of trying them. By PILLAR-D159 A, this record is merged as what was tried, the hosted tests stay one at a time, and the job's time is carried on by PILLAR-379 (the rendering tests hosted in the Mac app), PILLAR-380 (a pull request runs a module's tests only when it changed) and homelab issue 253 (the simulator on the CI VM), beside PILLAR-352 (the launch check leaves a pull request's job).

**Context.** On the Mac Studio's VM (6 cores, 8 GB, an iPhone Duo on iOS 27.1), `PillarTests` runs one test at a time. Whether the VM's simulator is slimmed, as the host's are, nobody has checked in the VM's image; what the logs show is below. In main's passing `test-ios` jobs from 161403549786 to 161945021177, the suites' printed times summed to the bundle's wall time to within 2 s; in 161977331143, 162101882883 and 162124296730 xcbeautify left one or two suites' ends unprinted (`MailModelTests` in the first two), so the sum can't be checked there; in 162124296730 the printed suites come to 344.5 s of the bundle's own 350.4 s. The hosted phase took 352 to 481 s. Xcode turns Swift Testing's parallelization on only with parallel testing. On a simulator, parallel testing runs the bundle on a clone of the simulator, which xcodebuild makes and boots.

**Where the hosted phase's time goes.** From each job's log: the phase from `unit tests (no retries)` to `unit tests took`, the first test by the bundle's `Test Suite 'All tests' started at` or, since 0154, the script's `the first test started` line, and each `Suite X passed after`. Seconds:

| Job (2026-12-28 UTC) | 161403549786, 00:11 | 161660735716, 10:26 | 161791718006, 14:22 | 161912777814, 17:55 | 161917882330, 18:30 | 161945021177, 19:24 | 161977331143, 20:18 | 162101882883, 23:21 | 162124296730, 23:57 |
|---|---|---|---|---|---|---|---|---|---|
| Hosted phase | 405 | 352 | 476 | 396 | 439 | 439 | 463 | 481 | 456 |
| Before the first test | 47 | 54 | 82 | 58 | 75 | 85 | 96 | 93 | 105 |
| `MailWebPageTests` | 157.7 | 146.9 | 199.4 | 158.6 | 169.0 | 161.0 | 166.4 | 175.9 | 155.1 |
| `MailModelTests` | 34.7 | 32.7 | 39.8 | 35.4 | 40.5 | 39.0 | not printed | not printed | 40.7 |
| `MailImagesTests` | 20.4 | 15.8 | 28.4 | 18.9 | 25.2 | 26.0 | 26.0 | 29.5 | 22.9 |
| `MailScreenshotTests` | 22.9 | 21.7 | 28.1 | 23.4 | 25.0 | 24.5 | 23.8 | 25.2 | 23.2 |
| `AvatarSourcesTests` | 23.6 | 23.1 | 25.7 | 24.1 | 24.8 | 24.5 | 24.4 | 25.2 | 25.9 |
| `RecipientAvatarTests` | 12.7 | 11.9 | 16.5 | 12.2 | 12.2 | 11.9 | 13.0 | 14.7 | 14.2 |
| `ContactPhotosTests` | 5.8 | 10.6 | 12.2 | 11.9 | 12.9 | 12.6 | 13.2 | 13.1 | 13.0 |
| `ComposeViewTests` | - | - | - | 11.6 | 12.9 | 12.8 | 13.0 | 12.5 | 13.9 |
| Four suites since moved to modules | 44.6 | - | - | - | - | - | - | - | - |
| Every other printed suite | 34.7 | 34.3 | 42.2 | 40.5 | 41.1 | 40.5 | 37.8 | 44.6 | 35.6 |

In 162124296730, the newest, the other printed suites over 1 s are `AvatarScrollTests` 7.6, `ThreadAvatarTests` 6.3, `AvatarAccessibilityTests` 5.0, `InboxRowAvatarTests` 3.8, `AvatarColoursTests` 2.4, `ComposeModelTests` 2.0, `ContactsSuggestionTests` 1.9, `ComposeOpenerTests` 1.7 and `SilentPushHandlerTests` 1.4; 25 more take 3.5 s together, and `DomainIconsInTheAppTests` has no printed end. The bundle reports 446 tests in 43 suites in 350.4 s.

The wait before the first test, and what was tried on it:

- 0154's lines split it in the two newest jobs: xcodebuild's first line came 55 s and 26 s into the phase, the test bundle started at 92 s and 105 s, and the first test at 93 s and 105 s.
- In both, the host's samples in the wait have the simulator's own processes at the top, at loads of 163 to 206 on 6 cores. In 162124296730, 18 s in: `PhotosPosterProvider` 100% twice, `EmojiPosterExtension` 100%, `ScreenTimeWidgetExtension` 47%, load 206; 82 s in: `diagnosticd` 62%, `MercuryPosterExtension` 38%, load 163. In 162101882883, 57 s in: `diagnosticd` 89% and 38%, `HearingWidgetExtension` 34%, `SleepWidgetExtension` 34%, load 172. That the simulator's start-up work is what holds the first test back is an inference: no run has separated the two.
- Locally (the first author's measurement, on the build at `3826419`), the result bundle's action log has 128 s from the test action's start to "Launch PillarTests", in a full run and in four one-suite runs, on a fresh boot and an old one, from the project and from an `.xctestrun` file. A `sample` of xcodebuild then showed every thread idle. Loading the project and the package graph is 4 to 6 s of it. CI shows no such fixed wait (1 s after the last suite, where locally xcodebuild waits 122 s), so the local 128 s isn't CI's wait.
- Not found: what xcodebuild waits on in CI between its first line and the test bundle's start (37 s and 79 s in the two jobs).

**What was tried.** Locally, on the Mac Studio's host (18 cores, an iPhone 18 Pro on iOS 27.0, slimmed by simslim's watch agent, which slims every simulator it boots, clones included), on the build at `3826419`. Each run was timed from the result bundle's action log ("Launch PillarTests", the test host's own run):

| Tests at once | Clones | Test host's run | Result |
|---|---|---|---|
| 1 (main) | none | 336 s | 499 passed |
| No cap | 1 | 194 s, then a second launch of 177 s after the host stopped | 6 failed, on their own waits and time limits |
| 2 (capped with `SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH`) | 1 | 259 s | 499 passed |
| 3 | 1 | 250 s | 499 passed |

Pull request #264 then ran the unit tests two at a time on CI, in run 52410349335, job 162120651537 (00:11 to 00:27 UTC, 2026-12-29). The unit phase took 728 s and failed, against 481 s in main's job 162101882883 one at a time:

- The clone booted inside the unit phase. The first test came 99 s in. Poster and widget extensions, `STExtractionService` and `amsengagementd` were among the busiest four in the samples at 126 and 193 s into the phase (at 126 s: `KaleidoscopePoster` 97% and 95%, `GradientPosterExtension` 96%, `EmojiPosterExtension` 83%), so for at least the first 95 s of tests and at most about 155 s, and none was in the next sample, at 253 s. Load reached 238, with 105 MB of swap. On main the same kind of processes lead the samples after the boot: in the 32 s between the boot and the unit phase (`MercuryPosterExtension` 94% in 162101882883) and in the wait before the first test, as above.
- `RecipientAvatarTests/aHeldLogoComesBeforeTheIconAndAfterThePhoto()` failed at its 60 s limit. Its result line was relayed at 00:20:06, but the stackshot testmanagerd took for it (00:18:26.027 to 00:18:31.030) holds the test's own frame, `RecipientAvatarTests.swift:112`, so it was running then; that it started about a minute before is inferred from the limit. The sample nearest that, at 00:18:22, has `SleepWidgetExtension` 94%, `amsengagementd` 87%, `STExtractionService` 77% and `AegirPoster` 44%. In the stackshot, the test host's threads wait on `SimRenderServer [5498]` (9 lines, after 2 hops). The 14 lines waiting on `SimMetalHost (Clone 1 of Pillar [5503])` are in `backboardd` (9), `SimMetalHost`'s own threads (4) and `SimRenderServer` (1), none in the test host. It doesn't show what `SimMetalHost` was waiting on, or that any poster extension was using it. xcodebuild then ended that test host and started another for the rest.
- After the last result at 00:21:40, xcodebuild relayed no result from the clone for 330 s. The script's allowance (0154), which on a clone counted from the last result, stopped the run at 300 s. After the stop xcodebuild printed 92 results that had finished in that time: 80 of `MailWebPageTests`, 331 s of test time, and 12 of `MailModelTests`. Nothing had hung. The results came late.
- The WebKit tests ran 2.5 to 7 times slower than one at a time: `remoteContentIsBlocked` 9.4 s against 3.8, `aLongOpenMailRegainsItsReloadBudget` 16.0 against 4.3, and `linksTakeTheAppsTintUnlessTheMailColoursThem` 3.4 against 0.49. `MailWebPageTests` took 447 s of test time against 176 s. They stayed slow in the last five minutes too, at a load of 5 to 12. One `com.apple.WebKit.WebContent` process was at 94 to 100% in four of the five samples then, and not among the busiest four at 00:22:25. The log doesn't show why.
- The result bundle had 498 tests, 497 passed and 1 failed. `MailModelTests/openingAnyOtherMailRecordsNothing()` has no result.

**What the logs show about the simulator on the CI VM.** The failed run's stackshot, at 00:18:26, lists 287 processes whose path is inside the iOS 27.1 runtime or the clone's device folder, with one `launchd_sim`, so one simulator: 26 whose names include "Poster" (`PosterBoard` among them) and 12 whose names include "Widget". The Mac Studio's own guidance for sessions says a slimmed simulator on the host runs about 75 processes where an unslimmed one runs about 290; nobody counted one for this record. The busiest-process samples of main's jobs show poster and widget extensions too. So the logs fit a simulator that isn't slimmed. They don't show whether the VM's image has any slimming: nobody has read the image or counted the processes of the simulator main's jobs use. Homelab issue 253 is to check that.

**Choice.** `scripts/test-ios` runs the hosted unit tests one at a time, on the simulator it boots, as before #264. There is no setting for a width. The UI tests are unchanged (0101).

**Why.**

- On the VM, two at a time was slower than one, and it failed a test that passes alone. Why the same change paid locally isn't settled. The host has three times the cores, and its simulators are slimmed, where the CI clone ran 287 of the runtime's processes; either could account for it, and no run has separated them (no unslimmed run on the host, no run on 6 cores).
- No change in reach could be shown to hold without spending Studio runs on guesses:
  - A longer allowance on a clone would only hide xcodebuild holding results back.
  - Booting the simulator first and cloning it after adds a boot of 40 to 60 s, and doesn't explain the slow WebKit tests at low load.
- Every hosted test that sets the fake Gmail server's process-wide mode is in `MailModelTests`, which is `.serialized`. So the one piece of shared state that is known to matter wasn't the cause. What two tests at once do share is the simulator's rendering: one GPU process for WebKit and the app, and the main actor. That fits the stackshot and the slow WebKit tests, but isn't proved.

**What is left to 6 minutes.** Main's newest passing `test-ios` job, 162124296730 (23:57:08 to 00:10:09 UTC, 781 s; main's jobs on 2026-12-28 took 610 to 817 s), phase by phase from its log:

| Phase | Seconds |
|---|---|
| Runner set-up, checkout and cache steps, before the script | 5 |
| Generating the project, checking the API code, setting up the simulator | 4 |
| Build for testing (the Release build beside it, 58 s) | 57 |
| Modules: build 57, tests 104 | 161 |
| Simulator boot | 39 |
| After the boot, before the unit phase, with no line of its own: the script runs only `simctl privacy grant pasteboard` there | 32 |
| Unit tests: 105 before the first test, 350 in the test bundle, 1 after | 456 |
| Result bundle, waiting for the Release build | 2 |
| Launch check | 20 |
| Warnings check | 0 |
| After the script | 5 |
| **Job** | **781** |

What each change is expected to take off, in order, against 360 s:

| Change | Takes off | Measured or estimate | Job after |
|---|---|---|---|
| PILLAR-352: the launch check leaves a pull request's job | 20 | Measured: the launch check's phase. The Release build beside the tests' build may also slow that build; not measured | 761 |
| The modules' tests leave `test-ios` for `test-mac` (0151, once `ci-complete` is required) | 161 | Measured: the modules' build and tests | 600 |
| PILLAR-380: a pull request skips unchanged modules' tests | 0 more once the modules have left `test-ios`; until then up to 161 on a pull request that touches no module | Estimate: its criterion 1 measures how often a module could be skipped | 600 |
| PILLAR-379: the rendering suites run hosted in the Mac app, off the simulator | Up to 201: `MailWebPageTests` 155, `MailScreenshotTests` 23, `MailImagesTests` 23 | Estimate: which of them can leave isn't known; their time in `test-mac` isn't counted here | 399 at best |
| Homelab issue 253: the VM's simulator slimmed, if it isn't | Not estimated: it bears on the boot (39), the wait before the first test (105) and the tests' own time | No measurement | - |

That leaves at least 39 s over 360 s with everything above but homelab 253, and only if all three rendering suites leave. The rest would have to come from homelab 253, the wait before the first test, or the 32 s after the boot, which no task covers.

**Alternatives.**

- Two at a time on a clone, as #264 first did: measured above.
- Two simulators, each running half the bundle by `-only-testing`: two first boots side by side, which 0153 found slows both, and two simulators in 8 GB.
- Shortening `MailWebPageTests`' own waits: most prove that nothing loads within a time, which a shorter time weakens, and the file moves with PILLAR-272.

**Reopen if.** CI's runner gets a simulator slimmed as the host's are (homelab issue 253), or more cores and memory; or a run shows what the WebContent process at 100% was doing, so that the WebKit suites can be kept apart from each other.
