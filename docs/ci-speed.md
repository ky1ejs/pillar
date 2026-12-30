# CI speed: where `test-ios` spends its time, and three ways to shorten it

An assessment, written on 2026-12-27 for task PILLAR-328 (replan PILLAR-327). Section 6, added on 2026-12-29 for PILLAR-379, measures which hosted tests could leave the simulator. It measures and recommends; it changes no workflow, script or cache. Every time is in UTC, and every number has its source beside it: a workflow run and job ID, a file and line, or a command. The commands are collected in the pull request that added this page. An estimate is marked as one, with its inputs.

Words used below:

- **The Studio**: the Mac Studio's two CI slots, label `pillar-mac`, each a macOS VM of 6 cores and 8 GB (ky1ejs/homelab `mac/ci/settings.nix` at main's `2df34eb`, lines 15 to 20). Pillar may hold one slot while Cut wants one, and both otherwise (`maxSlots = 1`, line 163).
- **GitHub's runner**: `xcode-27`, a standard GitHub-hosted runner of 3 M1 cores and 7 GB ([GitHub's runner reference](https://docs.github.com/en/actions/reference/runners/github-hosted-runners), read 2026-12-27).
- **Wait**: a job's `started_at` less its `created_at`, from GitHub's jobs API. **Run**: `completed_at` less `started_at`.

## Recommendations

| Way | Recommendation | Saving | Cost | Needs from Kyle |
|---|---|---|---|---|
| 1. GitHub's runner against the Studio, and the overflow (#229) | **Don't merge #229 as it stands; measure more first.** Its first overflowed job timed out at 60 minutes. | None today: an overflowed `test-ios` fails at its limit, against 11.7 minutes plus the wait on the Studio | No money: `xcode-27` is free for a public repository. A timed-out job is a red check and a re-run | A yes to a measurement with a longer limit (below), before any overflow |
| 2. More caching | **Do #227's compilation cache (already approved, decision 0141). Do no more than that.** | About 1 minute a job on the Studio, an estimate: about 35 s of build from #222's table and the 22 s cache download (section 3.3) | Studio disk, up to 3 GB | Nothing more: 0141 holds his yes, homelab #251 is merged |
| 3. Module tests without a simulator | **Do it, in parallel with the simulator, in the Mac app goal's own tasks.** As #224 builds it the module tests run before the boot, one after the other, and save nothing | About 1 minute a job against today's main, 2 against #224 as built: an estimate (section 4.4) | One more process on the 6-core VM while the hosted tests run | A yes to running `test-mac` on GitHub's runner, which changes 0128 |

Beyond the three: the largest single cost on the Studio per merge is now the UI suite, which runs twice for each merge that changes the app (section 5), and the largest cost inside `test-ios` is the hosted bundle's WebKit and view tests, run one after another, with half their time in parameterized tests the CI log doesn't print (section 1.2). Neither is one of the three, and both are bigger than what caching can still save.

How the three bear on each other:

- Caching and the overflow pull against each other. The compilation cache of #227 lives on the Studio's disk, and GitHub's runner can't read it. Main's runs save only the Studio's `-studio` key (decision 0051), so an overflowed job finds no cache (section 2.4).
- Module tests off the simulator and the overflow: on GitHub's runner the module tests would build GRDB and the modules for macOS from nothing until main saves `test-mac`'s GitHub-key cache, and again after each change of its key, which #224's own run on the Studio took 53 s for on 6 cores (section 4.4).
- Module tests off the simulator make #227's compilation cache matter more, since `ios/build/Modules` is not in any cache today (#224, "Not verified").

## 1. Where one `test-ios --no-ui` job spends its time on the Studio

### 1.1 The phases

Six passing jobs on the Studio since pull request #218 merged (2026-12-27 15:48:39), and #218's own run for the reading PILLAR-327 started from. Each phase is the difference of two timestamps in the job's log, read by `phases.py` (the pull request has it and the command).

| Run / job | Branch | Setup | Project and simulator | Build for testing | Boot | Unit tests | Launch check | After | Whole log | Wait |
|---|---|---|---|---|---|---|---|---|---|---|
| 52121038419 / 161165796102 (#218, before the merge) | `claude/ci-prs/pillar-311` | 24 | 4 | 42 | 52 | 514 | 22 | 2 | 661 | 4574 |
| 52132765833 / 161203310872 | `main` | 27 | 5 | 49 | 59 | 512 | 22 | 3 | 677 | 40 |
| 52137667760 / 161219073925 | `loop/sender-avatars/pillar-288` | 27 | 4 | 43 | 46 | 526 | 22 | 3 | 671 | 5565 |
| 52143966333 / 161239238745 | `loop/sender-avatars/pillar-324` | 27 | 4 | 46 | 60 | 479 | 25 | 3 | 643 | 2012 |
| 52151063815 / 161261917774 | `main` | 30 | 5 | 51 | 71 | 521 | 24 | 3 | 706 | 4830 |
| 52155127369 / 161274983293 | `loop/sender-avatars/pillar-292` | 28 | 4 | 47 | 51 | 598 | 22 | 3 | 753 | 2458 |
| 52157412665 / 161282269699 | `claude/ci-prs/pillar-321` | 46 | 6 | 69 | 66 | 554 | 23 | 3 | 766 | 673 |
| **Median of the six since the merge** | | **27.5** | **4.5** | **48** | **59.5** | **523.5** | **22.5** | **3** | **691.5** | **2235** |
| **Share of the medians' sum, 688.5 s** | | 4% | 1% | 7% | 9% | 76% | 3% | 0.4% | | |

Seconds throughout. What each phase holds:

- **Setup**: from the job's first log line to the "Run scripts/test-ios" step: the checkout and the restore of GitHub's build cache. Every one of these restored the cache (`Cache restored from key: test-ios-macOS-studio-xcode-3bc8c373…`). The restore alone took a median 22 s in 60 runs from 19 to 27 December (decision 0141 on #227's branch, "Context").
- **Project and simulator**: XcodeGen and creating the simulator, up to "building for testing".
- **Build for testing**: the script's own line, "built for testing in N s". The Release build for the launch check runs beside it, in the background, and takes 135 to 205 s (`check-ios-launch: built; … (+0 s, N s in all)`), so it is still building through the boot and into the unit tests.
- **Boot**: "booting" to "unit tests (no retries)".
- **Unit tests**: the script's own line, "unit tests took N s": the three hosted and hostless test bundles, one `xcodebuild test-without-building` (`scripts/test-ios`, line 429).
- **Launch check**: "waiting for the background Release build" to "test-ios: passed": installing and launching the Release build twice.
- **After**: the simulator's deletion, the warnings check and the job's own clean-up. These jobs saved no cache, since the key was unchanged.

Across the 17 passing Studio jobs of `test-ios` created from #218's merge to 2026-12-27 20:31, the run was a median 702 s (11.7 minutes), 634 to 768 s, and the wait a median 2744 s (45.7 minutes), 90th percentile 6337 s, at most 10578 s (`stats.py` over the jobs list; the jobs are listed by `list-jobs.sh`). A pull request's `test-ios` waits about four times as long as it runs.

PR 224's run on the Studio (52152960532 / 161268161093, `loop/mac-app/pillar-263`) is left out of the table: it runs the store and sync tests on macOS before the boot (section 4), so its phases differ.

### 1.2 Inside the unit tests

The three bundles run one after another, in one `xcodebuild`. Bundle 1 is `PillarTests`, hosted in the app; bundle 2 `PillarStoreTests` and bundle 3 `PillarSyncTests`, neither with a host app (`ios/project.yml`, lines 182 to 258). The log is held back by xcbeautify until each bundle ends, so a bundle's start is the time inside its own line `Test Suite 'All tests' started at …`, and its end the next bundle's start, or for the last, the line "unit tests took". "Printed" sums the duration beside each passed test that the job's log shows, which is what PILLAR-327's 219 s summed.

| Job | Before the first test | Release build ended, after the tests began | `PillarTests`: wall / printed | `PillarStoreTests` | `PillarSyncTests` |
|---|---|---|---|---|---|
| 161165796102 (#218) | 77 | 71 | 310 / 133.4 | 60 / 57.9 | 66 / 27.4 |
| 161203310872 | 56 | 57 | 323 / 138.4 | 63 / 60.3 | 69 / 29.8 |
| 161219073925 | 63 | 55 | 343 / 154.0 | 52 / 49.2 | 68 / 28.4 |
| 161239238745 | 36 | 30 | 319 / 138.2 | 53 / 50.6 | 70 / 30.3 |
| 161261917774 | 76 | 71 | 326 / 144.9 | 48 / 45.4 | 71 / 30.7 |
| 161274983293 | 78 | 65 | 381 / 170.0 | 70 / 67.4 | 68 / 29.3 |
| 161282269699 | 85 | 70 | 342 / 159.4 | 55 / 52.5 | 73 / 32.6 |

For #218's run that is the 295 s PILLAR-327 found: 77 s before the first test, 177 s in `PillarTests` (310 less 133), 2 s in `PillarStoreTests` and 39 s in `PillarSyncTests`. What it is:

**Most of it is tests: the parameterized ones, which the CI log doesn't print.** xcbeautify, which `scripts/test-ios` pipes `xcodebuild` through (line 304), prints no result line for a Swift Testing test that runs with arguments. Swift Testing's own output has one for each, such as `✔ Test aMailThatCappingDoesntFitIsZoomed(viewport:shape:) with 12 test cases passed after 17.665 seconds.`. This was found with the one local run the task allows (below): its raw `ios/build/xcodebuild.log` has 147 lines with "test cases", the result bundle's summary says "147 tests ran with dynamic parameters", and the xcbeautify output of the same run has none (`grep -c "test cases"`: 147 against 0, and 0 in job 161165796102's log). Summing every result line of the raw log per bundle (`rawsum.py`) accounts for each bundle's whole time:

| Bundle, local run | Swift Testing's run | Tests the CI log prints | Parameterized tests, not printed | Sum |
|---|---|---|---|---|
| `PillarTests` | 319.7 s | 150.2 s (735 tests) | 169.5 s (96 tests) | 319.7 s |
| `PillarStoreTests` | 41.7 s | 40.9 s (143) | 0.7 s (13) | 41.6 s |
| `PillarSyncTests` | 63.5 s | 26.0 s (240) | 37.5 s (38) | 63.4 s |

And the result bundle's action log has each test case's start and duration: in `MailWebPageTests`, the slowest suite, the 109 test cases follow each other with 0.09 s between them in all, over the suite's 146.2 s (`suitegaps.py`). So within the bundles there is no idle time to find: the time is in tests, and about 210 s of it is in parameterized tests the CI log hides. The five suites where the hidden time sits in every CI run read (suite time from the log's "Suite X passed after", less the tests it prints; `suites.py` on jobs 161165796102, 161261917774 and 161274983293):

| Suite | Suite's time | Printed tests | Parameterized, not printed |
|---|---|---|---|
| `MailWebPageTests` (`ios/PillarTests/Mail/MailWebViewTests.swift`, line 172) | 158.5 to 174.2 | 52.4 to 59.3 | 106.1 to 114.9 |
| `MailModelTests` | 25.6 to 35.8 | 7.0 to 14.4 | 16.5 to 26.4 |
| `DomainIconWalkTests` | 25.0 to 25.7 | 10.2 to 10.5 | 14.8 to 15.2 |
| `MailImagesTests` | 20.1 to 21.9 | 5.9 to 6.1 | 14.1 to 15.9 |
| `AvatarSourcesTests` | 16.8 to 23.4 | 7.1 to 9.0 | 9.7 to 14.4 |
| `SnoozeTests` (`PillarSyncTests`) | 47.9 to 48.8 | 12.4 to 13.2 | 35.5 |

In `PillarTests` the suites' own times add up to the bundle's wall time (307.6 s of 310 in #218's run, 319.7 s of 319.7 locally): its suites run one after another (`MailWebPageTests` is `.serialized` and `@MainActor`, line 170 to 171), so a 6-core VM and the 18-core host take the same five minutes over it.

**Before the first test (36 to 85 s on CI): not found.** In all seven CI jobs the first test starts between 1 s before and 15 s after the background Release build ends (the two columns above move together: 30 and 36 s in one job, 70 and 85 s in another), which points at the Release build holding the VM's 6 cores. But in the local run, on the 18-core host with the Release build done after 72 s, the action log's "Launch PillarTests" section starts 128.0 s after the test action does, and its first suite at 137.1 s, with no section in the log for that time (`actionlog.py`). The host was busy with other sessions and both CI VMs, so the local figure may not carry over. What was tried: the CI log (held back by xcbeautify, so it has no time for anything inside the test action), the result bundle's action log, and the timing of the Release build. What is left to try: a CI run that keeps its result bundle as an artifact, or that times `xcodebuild`'s first output line.

**The local run.** `PILLAR_TEST_SIMULATOR="Pillar Tests 328 @any/bridge-cse_01Pegyd1Q6dVaLTqwJpKdp2X" PILLAR_FETCH_XCODEGEN=1 scripts/test-ios --no-ui` at `5ad513c`, on the Mac Studio's host (its test action ran 20:26:13 to 20:35:37 by the result bundle), passed: "built for testing in 36 s", "unit tests took 566 s", 1,265 tests passed (the result bundle's summary). It ran on an iPhone 18 Pro with iOS 27.0, which this Mac's sessions use, not CI's iPhone Duo with iOS 27.1; the script uses an existing simulator of the name it is given. The simulator was deleted after it.

## 2. GitHub's runner against the Studio, and the overflow

### 2.1 Measured times

| Job | Where | Run | Wait | Source |
|---|---|---|---|---|
| `test-ios --no-ui`, today | Studio | median 702 s (11.7 min), 634 to 768 s, 17 jobs | median 2744 s (45.7 min), p90 6337 s | jobs created 2026-12-27 15:48 to 20:31, `stats.py` |
| `test-ios --no-ui`, today, cold cache | GitHub | **over 3901 s (65 min), still building when cancelled at its 60-minute limit** | 4 s | run 52159330700, job 161288462678 (#229) |
| `test-ios --no-ui`, cold cache, with PILLAR-339's logging | GitHub | 2436 s, stopped by the script: one unit test hung (`threeDomainsAreAskedAtOnce(signsOut:)`, a fault in the test, since fixed) | seconds | run 52185481006, job 161372721762 (#235, never merged) |
| `test-ios --no-ui`, cold cache | GitHub | 2280 s (38 min), ran to the end, two tests failed on a wait too short for 3 cores (since fixed) | seconds | run 52197472427, job 161411284204 (#235) |
| `test-ios --no-ui`, cold cache | GitHub | **1973 s (32.9 min), passed** | seconds | run 52227555862, job 161507666852 (#235) |
| `test-ios --no-ui`, warm cache | GitHub | 1481 s (24.7 min), **failed**: one unit test went over its suite's 60 s limit while the runner swapped (`theFirstUsableImageEndsTheAsking()`, its decode held in the app's code); a pass would have taken about 1570 s (26 min) | seconds | run 52258392693, job 161606071367 (#235), restoring run 4's cache |
| `test-ios --no-ui`, warm cache, second try | GitHub | **2027 s (33.8 min), passed**, on a later main than run 4's: the build was quicker, and the modules' tests and the simulator's waits took longer | seconds | run 52330786130, job 161849149740 (#235), restoring run 4's cache |
| `dead-code-ios`, today | GitHub | median 386 s (6.4 min), 339 to 497 s, 16 jobs | median 3 s, at most 13 s | jobs created 2026-12-27 15:48 to 20:31 |
| `dead-code-ios`, until #188 | Studio | median 136 s, 109 to 173 s, 12 jobs | median 4108 s | jobs created 2026-12-27 15:48 to 20:31 from runs whose `ci.yml` was from before #188 merged (18:46:31) |
| `test-ios` with the UI tests, 2026-12-26 | Studio | median 1674 s (27.9 min), 69 jobs | median 766 s | jobs created on 2026-12-26 |
| `test-ios` with the UI tests, 2026-12-26 | GitHub | never finished: "The hosted runner lost communication with the server" at 60 and 107 min | 7 s and 3 s | #196 (closed): run 52012938746 / job 160819374412 and run 52020084748 / job 160842234393 |
| `test-ios` with 22 UI tests, 2026-12-19 | Studio | median 335 s (5.6 min), 278 to 372 s, 8 jobs | median 418 s | jobs 155977866165, 155983429989, 155988280188, 155988533093, 155995040786, 155996501289, 155996544301, 155997246227 |
| `test-ios` with 22 UI tests, 2026-12-19 | GitHub | 840, 954 and 1385 s (median 15.9 min) | 3 s | jobs 155918201139, 155931810930, 155947348505 |

The 2026-12-19 Studio median leaves out the jobs before PILLAR-110 (#90) removed a 600-second wait for diagnostics; those took 872 to 941 s. #196's description gives the 26 December figures over its own window: a median wait of 17.7 and run of 26.4 minutes over 44 jobs. The 2026-12-26 row above is every job created that day.

#229's job: "Restore the build cache" took 0 s (19:25:05 to 19:25:05), so nothing was restored, and "Build and test" was still running when GitHub stopped the job at 20:30:00 ("The job has exceeded the maximum execution time of 1h0m0s", the job's annotation). GitHub kept no log: `gh api repos/ky1ejs/pillar/actions/jobs/161288462678/logs` answers 404 "The specified blob does not exist", as it did for #196's two jobs. The loop's parent read the log while it ran and noted the build's Swift compile time as 690.6 s over 56 tasks and the Release build as 797 s, against 117.5 s over 42 tasks and 165 s in #218's warm Studio run. Those two figures are that reading, not a file anyone can fetch now.

The six runs on the draft #235 (task PILLAR-339, decision 0154) kept their logs, since `scripts/test-ios` now stops itself at 3000 s. Run 4's phases, cold, against the Studio's job 161403549786: the tests' build 413 s (61), the Release build beside it 459 s (77), the modules' tests 289 s (102), the boot 61 s (62), the paste grant after it 98 s, 161 s before the first test, the hosted tests 970 s (405), the launch check 50 s, and "Save the build cache" 38 s, which saved 1.2 GB. The hosted tests are half the job and don't depend on the cache; the builds, 28% of it, do.

Run 5, warm, restored that cache in 38 s. Its phases: the tests' build 140 s, the Release build 141 s, the modules' tests 229 s, the boot 67 s, the grant 108 s, 137 s before the first test and the hosted tests 867 s. Then it failed, so it ran no launch check and saved no cache. The cache took 547 s off the two builds and 28 s off the modules' build. The failed test, `theFirstUsableImageEndsTheAsking()`, takes 0.006 s in run 4. In run 5 it hit its 60 s limit in the minute the runner swapped 840 MB, at a load of 500. The stackshot XCTest took shows the app's decode thread (`DomainIconImage`'s `.utility` queue) held in the kernel's low-priority I/O throttle at a page-in.

Run 6, warm, passed in 2,027 s, 54 s more than run 4's cold 1,973 s. It restored run 4's cache in 37 s through the Xcode-only prefix of the key, since #240 had changed `ios/project.yml`. It ran on main as of `6eaa6b8`, after the Mac app goal had moved tests from the hosted bundle into the modules: 508 hosted tests in 45 suites, against run 4's 839 in 57, and 783 module tests in 7 bundles, against 440 in 2. Here are its phases, with run 4's in brackets:

- the tests' build, 177 s (413);
- the Release build beside it, 204 s (459);
- the modules' tests, 436 s (289): 212 s to build them and 224 s to run them;
- the boot, 90 s (61), and the paste grant after it, 153 s (98);
- the wait before the first test, 379 s (161), and the hosted tests, 639 s (804);
- the launch check, 37 s (50).

So against run 4:

- **The cache:** the tests' build took 236 s less, and its restore cost 36 s.
- **Moving tests into the modules:** the modules' tests took 146 s more. Their build is in `ios/build/Modules`, which isn't in the cache's paths, and it grew by 77 s. The hosted tests took 165 s less.
- **The simulator's three waits:** they took 302 s more, at a load up to 530 and with up to 65 MB of swap (run 4: 476 and 0 MB). The unit tests' peaks, 732 and 1,020 MB (run 4: 504 and 371 MB), came later, in the hosted tests. The busiest processes were the simulator's own services.

The logs don't say why the simulator's waits grew. They grew in a stretch where neither the cache nor main's changes act, so they read as the runner's variance.

### 2.2 What GitHub allows, and what it costs

- **At once:** GitHub runs at most 5 macOS jobs at a time for an account on the Free, Pro or Team plan, shared between standard and larger runners ([Actions limits](https://docs.github.com/en/actions/reference/limits), read 2026-12-27). `dead-code-ios` takes one of the five for every pull request that changes the app.
- **Money:** standard GitHub-hosted runners are free in public repositories; larger runners are billed ([Actions billing](https://docs.github.com/en/billing/concepts/product-billing/github-actions), read 2026-12-27). `xcode-27` is a standard runner in the reference above, so a minute on it costs Pillar nothing. Which plan Kyle's account is on was not read; it doesn't change either answer.

### 2.3 When each is quicker end to end

End to end is the wait plus the run. On the Studio the run is 11.7 minutes and the wait grows with the jobs ahead. On GitHub's runner the wait is seconds and the run is 32.9 minutes cold (run 4, 2.1), with PILLAR-339's fixes; before them it ended in a failed job at the 60-minute limit.

How the Studio's wait grows with the queue a job joins: for each Studio job of the 24 hours to 2026-12-27 20:27, "ahead" is the number of Pillar Studio jobs created before it and not yet started when it was created, which is what #229's script counts (`queue.py`, over the same jobs list).

| Jobs ahead | `test-ios` jobs | Median wait (min) | p90 (min) |
|---|---|---|---|
| 0 | 5 | 0.7 | 8.0 |
| 1 | 3 | 15.9 | 16.1 |
| 2 | 11 | 17.9 | 34.6 |
| 3 | 8 | 38.9 | 52.5 |
| 4 | 13 | 45.4 | 71.3 |
| 5 | 8 | 58.9 | 86.5 |
| 6 | 8 | 55.5 | 77.1 |
| 7 | 6 | 56.5 | 122.8 |
| 8 to 10 | 9 | 62.5 to 72.9 | 74.8 to 88.7 |
| 12 or more | 14 | 62.2 | 104.2 |

From 0 to 5 jobs ahead the median wait rises by about 11.6 minutes a job (0.7 to 58.9), then levels off near an hour. Likely because a deep queue is mostly older runs that a newer push to the same pull request then cancels (`ci.yml` line 34 to 36, `cancel-in-progress: true`), and 36 of the last day's pull request `test-ios` jobs were cancelled. Most of this window is from before #218 took the UI tests out of `test-ios`, when it ran a median 27.9 minutes, so the wait per job ahead is likely lower now; the 17 jobs since #218 are too few to fit it again.

The Studio's own diagnostics agree on the size of the wait. `get_ci`, read at 2026-12-27 20:20:52: over the last 24 hours both slots were busy 92% of the time and a Pillar job was waiting in 95% of the 5-minute samples, with a 90th-percentile wait of 108 minutes, at most 172, and up to 16 queued. Over 168 hours: 58% waiting, p90 83 minutes. At that reading 7 Pillar jobs were queued, the oldest for 108 minutes, while slot 1 had been idle for 18 minutes and slot 2 was parked and held. Over the last week the Studio ran 874 Pillar jobs, a mean 10.3 minutes each, and 99 of Cut's.

So, with today's numbers:

- **Cold, the Studio is quicker up to 2 jobs ahead.** At 2 ahead a median 17.9 minutes of wait plus 11.7 of run is 29.6 minutes, under the cold 32.9; at 3 ahead it is 50.6 minutes, and the cold GitHub job wins from there.
- **Warm, it is the same: 33.8 minutes** (run 6, 2.1). Before any run, the page estimated about 33 minutes warm (2.8 times the Studio's 702 s, from `dead-code-ios`'s ratio). Run 5, warm, failed on one test after 1,481 s. Run 6 passed in 2,027 s on a later main, so the Studio is quicker up to 2 jobs ahead and GitHub's runner from 3, as for cold. The cache saves about 200 s net on the build. The hosted tests, the modules' tests and the simulator's waits are most of the job, and the cache doesn't touch them.

### 2.4 The overflow as #229 builds it

#229 (task PILLAR-332, open, not merged at 2026-12-27 20:30) has `ci.yml`'s `changes` job run `scripts/studio-queue`, which counts this repository's jobs queued for `pillar-mac`, and sends `test-ios` to `xcode-27` when the count is 4 or more (`OVERFLOW_AT=4`, `scripts/studio-queue` line 29 on its branch). Assessed against the task's points:

- **The threshold.** Its comment (lines 24 to 28) assumes about 5 minutes of wait per job ahead and a GitHub job 22 minutes longer than the Studio's. Measured: about 11.6 minutes per job ahead up to 5 (2.3's table), and a cold GitHub job over 53 minutes longer, since it was still building at 65. With the cold time measured since, 32.9 minutes (2.1), the Studio is quicker up to 2 ahead and GitHub's runner from 3, so the threshold would be 3, one below #229's 4.
- **Which jobs may overflow.** Only `test-ios`, as #229 has it. The UI suites must not: the two 26 December runs of the whole suite on GitHub's runner lost the runner at 60 and 107 minutes (#196). `dead-code-ios` is on GitHub's runner always (decision 0107).
- **What an overflowed run finds in GitHub's cache: nothing.** `gh api repos/ky1ejs/pillar/actions/caches` lists 22 caches at 2026-12-27 20:31, and every `test-ios` one has the Studio's key, `test-ios-macOS-studio-xcode-…`. No run has saved the GitHub key since main's runs moved to the Studio, so an overflowed pull request builds cold, at least on its first run; a cold job now finishes and saves one for its own pull request's later runs (2.1). A pull request restores caches of its own merge ref, its base branch and the default branch, and a pull request's cache "cannot be restored by the base branch or other pull requests" ([dependency caching](https://docs.github.com/en/actions/reference/workflows-and-actions/dependency-caching), read 2026-12-27). Only a push to main that ran `test-ios` on GitHub's runner, and finished, would make a cache other pull requests could read.
- **Where the change goes.** #229 adds a step after the template's in `mac-runner.yml` and leaves the template's lines untouched (its evidence, point 6), so the copy-whole rule in `mac-runner.yml`'s header (lines 7 to 10) still holds, with the new step to carry over by hand at the next copy. In homelab's template it would serve every repository, but Cut's workflow alone reads a health check and must never be moved by the queue (homelab `AGENTS.md`, `mac/ci/heartbeat`: "a long queue must not send Cut to GitHub's runners"), so it would be an option off by default. Pillar's own step needs Kyle's yes to the workflow edit (decision 0142, which #229 adds); the template needs a homelab decision.
- **What it can't do.** It decides when the run starts. A job already queued for the Studio stays there: moving it needs a workflow that cancels and re-runs jobs, with `actions: write`, which Pillar's workflows don't hold (`ci.yml` line 31 to 32 and the `changes` job's `actions: read`).
- **The cost.** No money (2.2). In the 24 hours to 20:27, 58 of the 85 Studio `test-ios` jobs a runner took joined a queue of 4 or more (`queue.py … test-ios`). Sent to GitHub at 60 minutes each, that is about 3,500 runner minutes a day, free, but at most 5 at once with `dead-code-ios` among them, so at that rate the overflow would itself queue on GitHub's side.

### 2.5 Recommendation

**Updated 2026-12-28, after the draft #235's six runs:** `test-ios --no-ui` now passes on GitHub's runner in 32.9 minutes cold (run 4) and 33.8 minutes warm (run 6). Both are inside the job's 60 minutes, and both are over the 30 minutes Kyle has since called the most CI may take. Kyle chose to keep the overflow, with its threshold set from these times (PILLAR-D154 A). By 2.3's table that is from 3 jobs ahead, one below #229's 4; PILLAR-332 sets it. What would bring the job under 30 minutes there is in the job, not the cache: shorter hosted tests (PILLAR-346), and the Release build and launch check out of a pull request's job (PILLAR-352). Booting the simulator beside other work is not one: PILLAR-345 measured three placements, none paid, and the boot stays alone (decision 0153). PILLAR-367 measures again once those are on main. The rest of this section is the recommendation as first written, before those runs.

**Measure more first, and don't merge #229 until a warm run on GitHub's runner exists.** The measurement PILLAR-D134 approved, a draft pull request whose own `ci.yml` sends `test-ios` to `xcode-27` twice, can't give a warm number under its own rules: going by #229's run, its first run would be cold and stop at 60 minutes before the "Save the build cache" step, so its second would be cold too. It was not opened for that reason; this page has no warm number. A warm number needs one of these, each Kyle's call:

1. The same draft with `test-ios`'s limit raised for that branch, as #196 did (150 minutes), so the cold run finishes and saves the cache its second run restores. A workflow edit on a branch that is never merged.
2. One push to main with `MAC_CI_RUNNER` set to `github` for one run, which also leaves main's GitHub-key cache that overflowed pull requests could then restore. A repository setting, and every macOS job of that run goes to GitHub, the two UI suites too, which have not finished there (#196). It also needs the repository variable `CI_ALWAYS_TEST_MAIN` set to `true` for that push, or a push whose pull request `scripts/ci-tested` doesn't name: a merge whose pull request already passed `test-ios` on the same tree skips it on main (decision 0107, `ci.yml` line 168, `scripts/ci-tested` line 57), and would measure nothing and save no cache. So two settings. Its cold `test-ios` would also have to finish inside 60 minutes to save the cache, which #229's did not.

If the warm run comes in near the 33-minute estimate, the overflow pays from about 3 jobs ahead and #229's threshold should come down; it would also need main to keep a fresh GitHub-key cache, which today no job saves. If it comes in near or over 60 minutes, it could win only from 5 jobs ahead and only with a limit above 60 minutes, and the overflow should not be built: the saving would have to come from the Studio's own queue (sections 4 and 5).

## 3. More caching

### 3.1 What the build cache saves today

| Run / job | Cache | Build for testing | Swift compile |
|---|---|---|---|
| 50550462416 / 155978273015 (PR 100's first Studio run, 2026-12-19) | not found | 62 s | 93 tasks, 114.6 s |
| 50553288310 / 155987003324 (PR 100's next run) | restored | 26 s | 35 tasks, 32.2 s |
| The six Studio jobs of 1.1 (today) | restored, every one | 43 to 69 s, median 48 | 42 tasks, 119.7 to 184.4 s |
| 52159330700 / 161288462678 (#229, GitHub's runner, today) | not found | not in the log GitHub kept (2.1) | 56 tasks, 690.6 s, the parent's reading |

On the Studio the cache halved the build on 19 December (62 against 26 s). Today a cached build still compiles 42 tasks for 120 to 184 s of compile time, because a fresh checkout gives every file a new time and Xcode compiles the app's own code again (decision 0141, "Context"). No Studio run since #218 has missed the cache, so today's cold build on the Studio is not measured; the 19 December one is from a smaller app.

### 3.2 What #222 measured, and what #227 does with it

#222 (closed, never merged) timed the build for testing in one Studio job, 52134964746 / 161210339240, on a DerivedData that already held a build. From its closing comment and decision 0141's table on #227's branch:

| Build | Seconds | Tasks answered by the compilation cache |
|---|---|---|
| As now: a fresh checkout | 39 | none |
| As now: one app file edited | 27 | none |
| An empty compilation cache | 49 | 0 of 648 |
| A full one, a fresh checkout | 10 | 48 of 49 |
| A full one, one app file edited | 15 | 42 of 49 |

#227 (open) turns that on for the Studio's jobs: SwiftPM's cache and Xcode's compilation cache on the Studio's own disk, filled only by a push to main that succeeds, and GitHub's build cache skipped when they are there. Its homelab half, ky1ejs/homelab #251, merged at 2026-12-27 20:01 (homelab main `2df34eb`: `caches = [ "swiftpm" "compilation" ]` for Pillar's entry, `mac/ci/settings.nix` line 173). Whether the Studio has applied it was not checked.

### 3.3 What is left to save

| Where | Today | With #227 | Left |
|---|---|---|---|
| Studio, build for testing | median 48 s (1.1) | about 10 to 15 s (#222, an estimate for a job that starts with no DerivedData, which #222 did not measure) | about 35 s a job |
| Studio, restoring GitHub's cache | median 22 s (0141) | 0: skipped | 22 s |
| Studio, the Release build beside the tests | 135 to 205 s, ending just before the first test starts in every CI run (1.2) | answered by the same cache, not measured | not known: at most the 36 to 85 s before the first test, if the Release build is what holds it back, which 1.2 could not settle |
| Studio, resolving packages | in the cache already: `scripts/test-ios` keeps package state while `ios/Package.resolved` agrees (0049) | SwiftPM's cache on disk | about 0 |
| GitHub's runner | no usable cache at all (2.4) | unchanged: the Studio's caches don't reach it | the whole cold build: 690.6 s of compile (the parent's reading) |

So on the Studio more caching is worth about one minute a job, at most two if the Release build answers from the cache too. That is 8 to 16% of an 11.7-minute job, and nothing of the wait the job spends in the queue except through shorter jobs ahead.

### 3.4 Recommendation

**Do #227, which Kyle has already said yes to, and nothing further for now.** Measure its first Studio runs after homelab #251 is applied: the build line, the "compilation cache" lines, and the time before the first test. A cache for GitHub's runner is only worth building if section 2's warm measurement makes the overflow worth having, and it would need main to run `test-ios` on GitHub's runner to save it. The two open decisions from 2026-12-20 overlap here: PILLAR-D50 (a DerivedData cache on the Studio) is the alternative decision 0141 turned down, since DerivedData reuse goes by file times and a fresh checkout defeats it; PILLAR-D49 (a pre-booted simulator) would take the 46 to 71 s boot off the job, but on a 6-core VM the boot already overlaps the Release build, so its saving is likely less than the whole boot (not measured). This page answers neither.

## 4. Module tests without a simulator

### 4.1 The bundles, and which need a simulator

| Bundle | Tests (#224's counts) | Host | Time on the Studio today (1.2) | Could run on macOS? |
|---|---|---|---|---|
| `PillarTests` | 787 | the app, `TEST_HOST` (`ios/project.yml` line 256) | 310 to 381 s | Mostly not yet: see below |
| `PillarStoreTests` | 154 | none | 48 to 70 s | Yes: #224 runs it with `swift test` on macOS |
| `PillarSyncTests` | 278 | none | 66 to 73 s | Yes: #224 too |
| `PillarUITests` | 108 | XCUITest | not in `test-ios` (`ui-tests` job, about 26 min) | No |

In `PillarTests`, 21 of its 52 test files name no iOS UI (no `import UIKit`, `SwiftUI` or `WebKit`, no `UIApplication`, `UIImage`, `UIView` or `WKWebView`, no `render(`), and hold 377 of its 831 `@Test` functions (`classify.py`, a reading of the source, not a build). Those 21 files' suites took 5.3 s of the bundle's 324 s in job 161261917774; the other 31 files' suites took 318.4 s. So moving the hosted bundle's logic tests off the simulator saves almost nothing: its time is in WebKit and view suites (1.2's table), which need iOS's UI or a macOS counterpart of it.

### 4.2 What the Mac app goal already plans

The Mac app goal (PILLAR-261, decisions 0125, 0126 and 0128) does this work:

- **PILLAR-263, pull request #224 (open):** `PillarStore` and `PillarSync` become the local package `ios/Modules`, and `scripts/test-modules` runs their tests on the Mac with `swift test`, from `scripts/test-ios`, before the simulator boots.
- **Decision 0126:** every one of the 13 modules' tests runs on the Mac with no simulator. That includes `MailWeb`, the HTML mail rendering, built for iOS and macOS, so `MailWebPageTests`, today's slowest suite, could run on macOS's WebKit once the code it tests moves there.
- **PILLAR-270 and decision 0128:** a `test-mac` job in `ci.yml` "with the same needs, if, runner choice … as `test-ios`", and `test-ios` stops running the module tests once `test-mac` does. That job would run on the Studio too, as a second job beside `test-ios`.

This page builds none of it and proposes no overlap: what follows is a measurement of #224's first run and what it shows.

### 4.3 What #224's run on the Studio shows

Run 52152960532, job 161268161093 (`loop/mac-app/pillar-263`, 765 s, against the 702 s median of 1.1):

| Phase | Seconds | Source line |
|---|---|---|
| Build for testing | 44 | "built for testing in 44 s" |
| `scripts/test-modules`: build for macOS | 53 | "test-modules: built in 53 s" |
| `scripts/test-modules`: tests | 61 | "test-modules: tests took 61 s" (278 tests in 14.4 s, 154 tests in 45.4 s) |
| Boot | 58 | 18:39:39.74 to 18:40:37.27 |
| Unit tests, `PillarTests` only | 454 | "unit tests took 454 s" |
| Launch check | 27 | to "test-ios: passed" |

The two hostless bundles leave the simulator (114 to 143 s there in 1.2's table) and come back as 114 s on macOS, run before the boot, one after the other. The job is no shorter: 765 s against the 702 s median, in one run. Its 53 s build is GRDB and the two modules compiled for macOS, which no cache covers (#224, "Not verified").

### 4.4 What running them in parallel would save

An estimate. `PillarTests` runs its suites one after another (1.2), on the main actor of the app, so the VM's cores are mostly idle while it runs. The local run shows it: `PillarTests` took 319.7 s on the 18-core host and 310 to 381 s on the 6-core VM. If `scripts/test-modules` ran beside the boot and the hosted tests rather than before them, #224's job would lose the 114 s it adds: about 2 minutes against #224 as built, and against today's main, which still runs the two bundles in the simulator, about 1 minute (765 less 114 is 651 s, against the 702 s median). Inputs: job 161268161093's lines above, 1.1's median and 1.2's bundle times; one run of #224, so the estimate is rough. Its risk is the VM's size: decision 0101 measured that a second simulator on this 6-core, 8 GB VM slows every test by as much as it saves; a macOS test process is lighter than a simulator, but that was not measured. Once the compilation cache of #227 covers `ios/build/Modules`, the 53 s build drops too.

A `test-mac` job of its own, as 0128 plans, is the other way to run them in parallel. On the Studio it takes a slot, and Pillar's jobs already wait 45 minutes for one (2.1), so it would make the queue longer for every pull request. On GitHub's runner it would start at once, needs no simulator, and costs nothing. Its build is cold only until main saves `test-mac`'s GitHub-key cache: 0128 gives it `test-ios`'s build cache steps with its own key, so a main push that runs it there saves a cache pull requests restore (`ci.yml` lines 190 to 191 and 212 to 214), unlike `test-ios` today, whose main runs save only the `-studio` key. The cost is a cold build after each key change, about 2.5 minutes there (an estimate: #224's 53 s on 6 cores at 2.3's 2.8 times), and a cache that goes stale while 0107 skips main's run.

### 4.5 Recommendation

**Do it, in the Mac app goal's own tasks: run `scripts/test-modules` in parallel with the simulator inside `test-ios`, and put `test-mac` on GitHub's runner rather than the Studio.** Saving: about 1 minute a `test-ios` job against today's main (an estimate), and no new Studio slot for `test-mac`. Cost: a change to `scripts/test-ios` in #224 or a follow-up, and a measurement of the VM under both loads. From Kyle: `test-mac` on GitHub's runner is a change to 0128's "same runner choice as `test-ios`", so it needs his yes as a new decision. The biggest saving in this area is not the hostless bundles but the hosted bundle's WebKit and view suites, which only move off the simulator when 0126's `MailWeb` and feature modules do.

## 5. Beyond the three: the UI suite, and needless jobs

The UI suite is the Studio's largest job. It runs only on main: `ci.yml`'s `ui-tests` and the TestFlight workflow's `ui-tests`, and on a labelled pull request through `ui-tests.yml` (decisions 0137, 0138, 0139).

| Job | Run | Source |
|---|---|---|
| `ci.yml` `ui-tests`, main | 1571 s (26.2 min), passed | run 52145098851 / job 161242827839 |
| TestFlight `ui-tests`, main | 1571 s (26.2 min), passed | run 52150729776 / job 161260956621 |
| `ui-tests.yml`, labelled pull request | 1426 s (23.8 min), passed | run 52136261105 / job 161214560964 |
| `ci.yml` `ui-tests`, main | 2724 s, stopped at its 45-minute limit | run 52132765833 / job 161203311069 |

So a merge that changes the app costs the Studio about 52 minutes of UI suite, in two jobs of 26 minutes, beside a pull request `test-ios` of 11.7. Pillar's Studio jobs created since #218 merged and finished by 2026-12-27 20:15 took 3.8 slot-hours of `test-ios` (21 jobs), 2.0 of `ui-tests` (4 jobs) and 0.4 of `dead-code-ios` (12 jobs, from runs with a `ci.yml` from before #188): the UI suite was a third of the slot time in 4 of 37 jobs (sum of the run of every job a Studio runner took, from the jobs list). PILLAR-312 removes `ci.yml`'s copy for pushes the TestFlight workflow covers, which halves that. The job cut off at 45 minutes is what PILLAR-326 (#230, open) looks into: its log has nothing from the start of the UI tests at 16:39:23 to the cancel at 17:22:23 (#230's description). #230 found a slow mode on this Mac's host in which each UI test's tear-down waits about 120 s in `XCTCrashLogTracker.waitForPendingCrashlogs`, and #224 saw the same 120-second wait locally on every UI test; #230 says it isn't known to happen in CI. Where it does, a UI run's time is not a measurement of the suite.

Needless Studio jobs: a pull request behind main can run `test-ios` for main's own commits when they touch the app (PILLAR-D136, fixed in PILLAR-312), and 36 pull request `test-ios` jobs of the last 24 hours were cancelled by a newer push, some after a runner took them. Each of these holds a slot that a waiting job could use; neither is one of the three ways, and both shorten the queue that sections 2 and 4 depend on.

## 6. Which hosted tests could leave the simulator (2026-12-29, PILLAR-379)

Kyle asked, on 2026-12-28, "Why are we still using the sim?" and "So there no way we can skip the sim?". This section answers with a run. Decision 0166 records what changed.

**The answer: no, not now.** The simulator's own costs are its boot and the wait before the first hosted test: 39 s and 105 s in main's job 162124296730. They stay while any hosted test does. About 267 s of the hosted bundle's 350 s tests the iPhone's own views, the iPhone's WebKit layout or iPhone-only features, and Kyle kept another 75.6 s on the simulator, the mail tests that would rest on macOS's WebKit standing in for the iPhone's (PILLAR-D160 B). If everything marked "can leave" below left, the hosted phase would go from 456 s to about 448 s. Had he accepted the stand-in, it would have been about 372 s. The job would still boot a simulator either way.

The Mac's bundle stays in the repo and runs only when asked: `scripts/test-mac --mail-web` builds `PillarMacMailTests` from its own scheme and runs it after `PillarMacTests`. CI's `test-mac` passes no option, so it builds and runs what it did before (decision 0166). It is kept for `MailWeb`'s move into its module (PILLAR-272) and for a move of tests should PILLAR-D160 be reopened.

### 6.1 `MailWebPageTests` on the Mac

What stopped it building for macOS was one file of app code, `ios/Pillar/Mail/MailWebView.swift`, at `efcdf73`. The other three files of the mail web view, `MailImages.swift`, `RemoteImages.swift` and `RemoteImageLoader.swift`, built as they are. `MailWebView.swift` stopped at `import UIKit`. With that line alone changed, 24 errors remained, in four places:

- the link tint, `UIColor` and `UITraitCollection`;
- the default browser, `UIApplication`;
- the web view's set-up: `dataDetectorTypes` and everything on `scrollView`, which macOS's web view doesn't have, with `isOpaque`, `backgroundColor`, `overrideUserInterfaceStyle` and the content-size observation;
- the SwiftUI wrapper, a `UIViewRepresentable`.

Decision 0166 puts the Mac's half in `#if os(macOS)`, and `PillarMacMailTests` builds the four files with the iPhone's own test file. The test file has its own iPhone-only parts behind `#if os(iOS)`: the window host, two image renderers, Quick Look and the two tests of the SwiftUI wrapper.

| Run | Where | Tests (cases) | Passed | `MailWebPageTests` | Start of the phase to the first test |
|---|---|---|---|---|---|
| main's job 162124296730, `test-ios` | Mac Studio VM, iPhone Duo, iOS 27.1 | 64 (125) in the 5 suites | all | 155.1 s | 105 s into the unit phase, after a 39 s boot |
| local, `scripts/test-mac` at `871991b` | Mac Studio host, macOS 27.2, no simulator | 58 (107) | all | 82.7 s | about 1 s: the step took 84 s, its tests 82.7 s |
| local, before the three tests below were put behind `#if os(iOS)` | same | 61 (121) | 58; 3 failed | 101.3 s | about 1 s |
| the pull request's first `test-mac`, run 52428714559, job 162182610294, at `871991b` | Mac Studio VM, 6 cores, 8 GB, no simulator | 58 (107) | 55; 3 failed, 15 issues | 97.6 s | 1 to 4 s: the step took 99 s, its tests 97.6 s; xctest writes its output at the end, so the log can't place it closer |
| the same run's `test-ios`, job 162182610266 | Mac Studio VM, iPhone simulator | 64 (125) | all | 166.3 s | |
| local, the same bundle with `AppleShowScrollBars` set to `Always` in the test process | Mac Studio host | 58 (107) | 55; the same 3 failed, the same 15 issues | 82.7 s | |
| local, `scripts/test-mac` at `38f7e58`, with overlay scroll bars pinned (the same code as `f012fa1`) | Mac Studio host | 58 (107) | all | 81.3 s | about 1 s: the step took 82 s |
| the pull request's `test-mac` at `f012fa1`, run 52437478189, job 162212130747 | Mac Studio VM, no simulator | 58 (107) | all | 94.1 s | 1 to 4 s: the step took 95 s, its tests 94.075 s |
| the same run's `test-ios`, job 162212130565 | Mac Studio VM, iPhone simulator | 64 (125) | all | 161.0 s | |

The local time this section uses is 81.3 s, the run at `38f7e58`. The 82.7 s and 101.3 s rows are earlier runs, at `871991b` and before three tests went behind `#if os(iOS)`. The times are not like for like: the local run was on the host, with 18 cores and other sessions' load, and the jobs on a VM with 6. The suite is `.serialized`, so its time is mostly its own waits, and cores matter little (1.2). On the VM the passing run took 94.1 s, 13 s more than on the host, and 67 s less than the simulator's run of all 64 tests in the same CI run.

In those runs `PillarMacMailTests` ran in every `test-mac`. It no longer does: `scripts/test-mac --mail-web` runs it, and CI passes no option. The numbers above are its measurement.

**What failed in the VM, and why.** `aMailMadeForTheDevicesWidthKeepsItsPhoneLayout`, both cases of `anImageThatLoadsLaterUndoesTheCaps` and 6 of the 11 cases of `anImagesSpaceIsHeldBeforeItLoads` found the page 17 points narrower than the window's 390. One example: "Banner before it loaded: 317.0 by 95.09375", where the test expects 334 by 100.2. The VM has no trackpad, so macOS shows scroll bars that are always visible. While a page is measured the web view is shorter than its mail, so WebKit shows a vertical scroller, and that scroller takes 17 points of the layout width. The host's trackpad gives it overlay scroll bars, which take none, as the iPhone's scroll indicators take none. With `AppleShowScrollBars` set to `Always` in the test process alone, the host fails the same 3 tests with the same 15 issues. So the Mac's test window now sets overlay scroll bars for its own process, and every test is unchanged. Nothing failed for what the VM lacks. Its windows ordered front, and its web views loaded and laid out in the VM's own session and graphics, on 6 cores and 8 GB. All three failing tests are among those marked "Must stay" in 6.2. The failure is one more case of the finding there: a pass on the Mac depends on the Mac's own settings, which the iPhone doesn't have. The run also logged 264,000 colour space lines from the test file's Mac-only PNG helper, two a pixel. The helper now writes the bytes.

### 6.2 Whether the Mac's pass proves what the iPhone's does

Each test of the five suites is in one group. The simulator column is from job 162124296730, and the Mac column from the local run at `871991b`, 82.7 s, the one run whose times were split by group; the run at `38f7e58` took 81.3 s in all.

The verdicts are the three of criterion 4: can leave now, can leave once named code moves, or must stay. Kyle answered PILLAR-D160 on 2026-12-29 with B: macOS's WebKit doesn't stand in for the iPhone's, so the groups that would rest on it must stay.

| Group | Tests (cases) | Simulator | Mac | Same code and assertion? | Verdict |
|---|---|---|---|---|---|
| Logic: navigation, the head, height and width sums, the scheme task, the fetch slots' queue, the configuration | 19 (22) | 0.8 s | 0.8 s | Yes. No layout is involved | Can leave now |
| Loading: scripts off, remote content blocked, the image check, tracking pixels, the image cache, fetch slots | 15 (22) | 33.5 s | 19.3 s | The same Swift and scripts, and the same assertions. The WebKit build differs: macOS's, not the iPhone's. FR-25's privacy guarantee rests on the iPhone's | Must stay: macOS's WebKit doesn't stand in for the iPhone's (PILLAR-D160 B) |
| Process end: reload after the content process dies, the reload budget | 4 (4) | 11.9 s | 5.3 s | The same code and assertions: the test kills the process by its ID on both. The WebKit build differs, as for loading | Must stay, as for loading (PILLAR-D160 B) |
| Fixed height: the view as tall as the mail, however it ends, also with a stalled image | 4 (15) | 7.3 s | 2.3 s | The same code and assertions: the first measurement runs the same script, from the same two signals. The page is laid out by macOS's WebKit | Must stay, as for loading (PILLAR-D160 B) |
| Resize: the height after a width change, a mail laid out by the view's height | 3 (4) | 14.3 s | 13.1 s | No. A width change reaches the page through the Mac's frame-change notification, not the iPhone's content-size observation | Must stay |
| Viewport, zoom and capping | 7 (34) | 54.8 s | 29.8 s, 6 tests | No. macOS's WebKit ignores `<meta name="viewport">`, so a test that the app's viewport beats the mail's passes on the Mac whatever the app's script does. `aMailThatCappingDoesntFitIsZoomed` fails 2 of its 12 cases there: a box under a fixed height stays capped at full size | Must stay |
| Sender layout: spacing, margins, held image boxes, fonts, link tint | 9 (20) | 23.8 s | 12.1 s, 7 tests | The same app style and script, laid out by another platform's WebKit. `aMailKeepsItsSendersSpacing` fails on the Mac: the gap under the scaled banner is 1.05 points off the ordinary web view's, over its 1 point. `linksTakeTheAppsTintUnlessTheMailColoursThem` fails because the tint is in the app's asset catalogue, and the Mac's bundle has no app | Must stay |
| iPhone only: Quick Look, and the SwiftUI wrapper's footer and text fallback | 3 (4) | 8.8 s | not built | No. `QLPreviewController` and the `UIViewRepresentable` are iPhone only | Must stay |
| **All** | 64 (125) | 155.1 s | 82.7 s, 58 tests | | 0.8 s can leave now. 154.3 s must stay, 52.7 s of it by PILLAR-D160 B alone |

What stopped each of the 6 tests that don't run on the Mac, by kind:

- **iPhone only by nature:** `quickLookLoadsNoRemoteContent`, iOS's `QLPreviewController`; `theFooterAppearsAtTheMeasuredHeightBeforeAStalledImageFinishes` and `aMailThatKeepsEndingTheProcessShowsAsText`, the iPhone's SwiftUI wrapper. The Mac app would need its own.
- **Where the code lives:** `linksTakeTheAppsTintUnlessTheMailColoursThem`, since the tint is in the app's asset catalogue. It passes hosted in the Mac app, whose catalogue has the same colour, but that host's sandbox fails 14 other tests (decision 0166).
- **A real difference in rendering:** `aMailKeepsItsSendersSpacing`, a 1.05 point gap; `aMailThatCappingDoesntFitIsZoomed`, two mails whose caps the iPhone undoes and the Mac keeps.

Nothing leaves the simulator in this change. Of the 42 tests that run the same code, only the logic, 0.8 s, runs no WebKit and could leave. The other 23, 52.7 s, would have left had Kyle accepted macOS's WebKit as a stand-in for the iPhone's; by PILLAR-D160 B they stay. When `MailWeb` becomes a module (PILLAR-272), decision 0126's "each module's tests run on the Mac" doesn't cover its resize, viewport and sender-layout tests: those still need iOS.

### 6.3 Every suite in the hosted bundle

From main's job 162124296730. The times are each suite's own "passed after"; `DomainIconsInTheAppTests` prints none, so its time is the sum of its tests. "Now" means the code a suite tests builds for macOS today, in a module or as `PillarMacMailTests` builds the mail web view. "After a move" names the module decision 0126 puts the code in. "Stay" gives the reason.

| Suite | Time (s) | Verdict | Why |
|---|---|---|---|
| `MailWebPageTests` | 155.1 | 0.8 now, 154.3 stay | 6.2. 52.7 s of the stay is the loading, process-end and fixed-height tests, by PILLAR-D160 B |
| `MailModelTests` | 40.7 | Stay | It drives `MailModel`, a module's, through the iPhone's inbox and thread views, and renders each odd mail in the iPhone's web view (`everyOddMailRendersInTheWebView`, 16.9 s). The model's own tests are in `MailFeatureTests` |
| `AvatarSourcesTests` | 25.9 | Stay | The iPhone's inbox rows and thread header in a window. The avatars' logic is tested in `PillarAvatarsTests` |
| `MailScreenshotTests` | 23.2 | Stay | Bug report screenshots of the iPhone's views. Bug reporting is the iPhone's (0126) |
| `MailImagesTests` | 22.9 | Stay | `MailImages.swift` builds for macOS, but its tests render in WebKit, with the same window host as `MailWebPageTests`: they would rest on macOS's WebKit standing in for the iPhone's, which PILLAR-D160 B declined. Not run on the Mac |
| `RecipientAvatarTests` | 14.2 | Stay | The iPhone's compose rows and `UITextView` |
| `ComposeViewTests` | 13.9 | Stay | The iPhone's compose view |
| `ContactPhotosTests` | 13.0 | Stay | The iPhone's inbox and thread views |
| `AvatarScrollTests` | 7.6 | Stay | Scrolling the iPhone's inbox, a `UICollectionView` |
| `ThreadAvatarTests` | 6.3 | Stay | The iPhone's thread view, drawn |
| `AvatarAccessibilityTests` | 5.0 | Stay | The iPhone's views' accessibility |
| `InboxRowAvatarTests` | 3.8 | Stay | The iPhone's inbox row, `UIFont` and `UITraitCollection` |
| `AvatarColoursTests` | 2.4 | After a move: `PillarUI` (PILLAR-268) | The theme's colours, read as `UIColor`: a per-platform read on the Mac |
| `ComposeModelTests` | 2.0 | After a move: `ComposeFeature` (PILLAR-266) | The model moves. Its `UITextView` keys stay with the iPhone's view |
| `DomainIconsInTheAppTests` | 1.9 | Stay | The live app's wiring, `AppEnvironment` |
| `ContactsSuggestionTests` | 1.9 | After a move: `ComposeFeature` | `ComposeModel` |
| `ComposeOpenerTests` | 1.7 | Stay | The iPhone's root view and its compose sheet |
| `SilentPushHandlerTests` | 1.4 | Stay | Push is the iPhone's (0126) |
| `RootViewTests` | 0.9 | Stay | The iPhone's root views |
| `ComposeAttachmentTests` | 0.8 | Stay | Renders the iPhone's compose view |
| `RecipientChipTests` | 0.6 | Stay | The iPhone's chip field |
| `RecipientSuggestionModelTests` | 0.5 | After a move: `ComposeFeature` | The suggestion model |
| `SignInWiringTests` | 0.2 | Stay | The app's wiring |
| `SyncFailureTests` | 0.1 | Stay | Renders the iPhone's inbox |
| `MailtoLinkTests` | 0.1 | After a move: `ComposeFeature` | `MailtoLink`, `ComposeModel` |
| `PushRegistrationTests` | 0.1 | Stay | Push is the iPhone's |
| `UITestScenariosTests` | 0.1 | Stay | The iPhone's UI test scenarios |
| `BugReportingTests` | 0.0 | Stay | Bug reporting is the iPhone's |
| `InboxSwipeTests` | 0.0 | Stay | `UITouch` and `UIScrollView` |
| `MessageTextTests` | 0.0 | Now | `LinkedText.swift` imports only Foundation and `PillarSync` |
| `ReportDiagnosticsTests` | 0.0 | Stay | Bug reporting is the iPhone's |
| `BrandAssetsTests` | 0.0 | Stay | The iPhone's asset catalogue and launch screen |
| `ReplyRulesTests` | 0.0 | After a move: `ComposeFeature` | `ReplyRules` |
| `MailWidthTests`, `MailHTMLTests`, `MailNavigationTests`, `MailHeightTests` | 0.0 | Now | They run on the Mac in `PillarMacMailTests` (6.2, logic) |
| `AppEnvironmentTests` | 0.0 | Stay | The app's wiring |
| `RemoteImagesTests` | 0.0 | Now | `RemoteImages.swift` builds for macOS |
| `SplashGateTests`, `LetterDropTests` | 0.0 | After a move: `PillarUI` | The brand |
| `DraftPlaceTests` | 0.0 | After a move: `ComposeFeature` | Where a draft lives |
| `InfoPlistTests` | 0.0 | Stay | The iPhone's Info.plist |

Summed, with the times rounded as shown:

- Can leave now: about 1 s (0.9 s): `MailWebPageTests`' logic, 0.8 s, and the suites under 0.1 s.
- After a move: 7.0 s.
- Must stay: about 342 s. That is about 267 s of the iPhone's own views, WebKit layout and iPhone-only features, and 75.6 s that runs the same code on macOS's WebKit, kept by PILLAR-D160 B: `MailWebPageTests`' loading, process-end and fixed-height tests, 52.7 s, and `MailImagesTests`, 22.9 s.

The phase is 456 s: the 105 s before the first test and the bundle's 350 s. If every "can leave" suite left, 0.9 s now and 7.0 s after the moves, it would take 456 - 7.9 = about 448 s. Had Kyle accepted macOS's WebKit, the 75.6 s would have left too: 448 - 75.6 = about 372 s. The simulator's boot, 39 s here and 61 s in 0153's runs, stays in both. `test-mac` would take on what moved, at about the Mac's times in 6.2.

## 7. Inside each hosted test (2026-12-29, PILLAR-390)

The table of the 40 slowest hosted tests, with the cause of each, is below. Decision 0176 has the rule for new tests, what changed, and what is left by cause. In short, the hosted bundle's 346 s in main's job 162516334361 was:

- about 110 s of fixed sleeps in the tests,
- about 100 s of WebKit's own work, since every test makes a new web view, and with it a new content process,
- about 100 s of full-window drawing in the avatar and screenshot suites.

About 50 s of those sleeps waited for the mail web view's measurement. They now wait on `MailWebPage.isMeasuring`, and every wait helper checks every 10 to 20 ms. Locally, the tests both versions ran went from 348.9 s to 277.6 s. The rest of the sleeps, about 55 s, prove that something doesn't happen, and they stay until a signal can prove the same. The wait before the first test isn't in the tests: locally the host app is installed 135 s into the phase.

### 7.1 The 40 slowest hosted tests

Seconds for all of a test's cases. "Before" is main's job 162516334361, at `9599d8c`. "After" is #283's job 162639766840, on the same 290 tests as main's jobs 162537242479 and 162586763256 (the description of #283 has those two columns too). Compose's tests had moved to `ComposeFeature`'s module by then, except the four view tests below. The file and line numbers are of main at `9246161`, before the change. "Negative" is a fixed wait that proves something doesn't happen, which stays (decision 0176); "signal" is a settle time that now waits on `MailWebPage.isMeasuring`.

| # | Test (cases) | Before | After | What the time is |
|---|---|---|---|---|
| 1 | `aMailWithItsOwnViewportFitsAndSettles` (4) | 18.1 | 9.6 | `MailWebViewTests.swift:1104` waited 2 s for the measurement to settle (signal), and `:1106` waits 2 s to show no more heights come (negative): 16 s of sleeps |
| 2 | `aMailThatCappingDoesntFitIsZoomed` (12) | 17.8 | 5.0 | `fitted()`'s settle of 1 s at `:1256`, 12 s in all (signal). The rest is 12 web loads |
| 3 | `anImagesSpaceIsHeldBeforeItLoads` (11) | 16.9 | 8.8 | Settles of 0.5 s at `:1662` and 0.3 s at `:1668`, 8.8 s (signal). Two web views each, the reference one polled every 100 ms at `:1569` |
| 4 | `everyOddMailRendersInTheWebView` (21) | 15.5 | 11.5 | `OddMailTests.swift:102`'s settle of 0.3 s, 6.3 s (signal). A store built for each case, a web load, a 100 ms poll at `:139` |
| 5 | `everyAvatarFollowsContactsThatChangeSeveralTimesInAFrame` (3) | 15.2 | 11.3 | 30 rounds of full-window drawings of 15 avatars, polled every 100 ms (`AvatarSourcesTests.swift:743`). No sleep: drawing |
| 6 | `misnestedPixelsMakeNoConnection` (8) | 10.3 | 12.8 | 0.5 s "no connection" waits at `:384` and `:389`, 4 to 8 s (negative). 16 web loads |
| 7 | `withNoContactsAndNoNetworkEveryAvatarShowsInitials` | 9.5 | 10.2 | `OpenedDomainTests.swift:295`, 0.5 s "still initials later" 10 times, 5 s (negative). Two fake-Gmail syncs, 20 full drawings at 390×1200 and 20 PNG attachments |
| 8 | `aMailLaidOutByTheViewsHeightSettles` (2) | 9.0 | 4.9 | `:986`'s settle of 2 s (signal) and `:988`'s "stops changing" 2 s (negative): 8 s |
| 9 | `webKitLoadsSelectedCIDImagesAndKeepsResponsiveAttachments` (11) | 8.7 | 12.2 | 11 web loads, polled every 100 ms (`MailImagesTests.swift:268`). WebKit's work |
| 10 | `aBoxTooWideForThePhoneIsCapped` (5) | 7.4 | 2.2 | `fitted()`'s 1 s, 5 times (signal) |
| 11 | `scrollingALongInboxLooksNothingUpOnTheMainThread` | 6.2 | 4.6 | Real work: a 500-message inbox scrolled, 25 pictures in 1.9 s |
| 12 | `quickLookLoadsNoRemoteContent` (2) | 6.1 | 6.1 | `:271`, 3 s for each case: Quick Look's load and "no connection" (negative) |
| 13 | `aPhotoTakesTheInitialsCircleAndAddsNoHeight` (12) | 5.7 | 5.4 | `ImageRenderer` at scale 3, twice for each text size. Real drawing |
| 14 | `aPhotoReplacesWhatWasThereAndGivesItBack` (3) | 5.5 | 5.0 | An icon walk and decode to disk for each case (`iconsOnDisk`), 6 shots polled every 100 ms |
| 15 | `aReusedRowNeverShowsAnothersPicture` | 5.4 | 5.5 | `watch()` watches every frame for at least 0.5 s, 7 times (`:440`, negative "in no frame"), and a 0.75 s slow answer at `:455`, which is what the test is about: 4.25 s |
| 16 | `onlyVerifiedMailFromTheCompanyShowsItsLogo` (7) | 4.9 | 5.0 | `:190`, 0.5 s "no logo comes" 5 times (negative), and an icon walk for each case |
| 17 | `everyAvatarIsBlack` (3) | 4.3 | 6.1 | `MailScreenshotTests.swift:414` slept 100 ms before every capture. Bugger's capture with a PNG encode |
| 18 | `eachCompanyShowsItsPictureAndIsAskedOnce` | 4.3 | 4.9 | `CompaniesTests`' `settle()` of 0.5 s, 4 times (`:154`, negative), and 100 ms polls |
| 19 | `theParsedMailsViewportIsRestored` (9) | 4.2 | 3.8 | 9 web loads, one of a 4,000-paragraph mail. WebKit's work |
| 20 | `aMailThatKeepsEndingTheProcessStopsLoadingAgain` | 3.9 | 3.7 | 4 content-process kills and reloads, then `shows(tries: 20)`, 2 s "never comes back" (`:1333`, negative) |
| 21 | `signOutRemovesThePictureAndTheAnswer` (3) | 3.8 | 3.8 | `DomainIconsInTheAppTests`' `settle()` of 0.3 s (negative), and icon walks to disk |
| 22 | `aSenderNeverOpenedShowsItsMainDomainsIcon` (5) | 3.8 | 3.9 | `:223`, 0.5 s "no icon comes" 4 times (negative) |
| 23 | `ccAndBccOpenOnTheControlCloseOnceEmpty…` (Compose) | 3.7 | 4.3 | `until()` (`ComposeViewTests.swift:186`) goes on checking after its condition holds; `type()` sleeps 150 and 100 ms (`:239`, `:241`). Left for compose's task |
| 24 | `theWebViewIsAsTallAsAMailEndingIn` (7) | 3.3 | 3.1 | 7 web loads, `eventually` polled every 100 ms (`:2077`) |
| 25 | `aLongOpenMailRegainsItsReloadBudget` | 3.1 | 3.2 | 6 content-process reloads. Real work |
| 26 | `remoteContentIsBlocked` | 3.0 | 3.4 | `:234`, 2 s "no connection" (negative) |
| 27 | `httpsImagesLoadAndLikelyTrackingPixelsDont` | 2.9 | 3.3 | `:333`, 2 s "no pixel connects" (negative) |
| 28 | `aRowShowsItsCompanysIconWithNothingOpened` (2) | 2.9 | 4.1 | `:562`'s 0.5 s "not asked while away" and `:576`'s 0.3 s (negative), and a fake-Gmail sync |
| 29 | `theComposeSheetCoversTheInboxAndItsFieldsAreBlack` | 2.8 | 2.8 | The sheet's animation, and captures after a 100 ms sleep each |
| 30 | `theInboxRowsAreBlackAgainAsARealSheetStartsToGo` | 2.8 | 2.7 | Asserts during the sheet's dismissal, so animations stay on for it. Captures as above |
| 31 | `aHeaderKeepsItsLinesClearOfTheAvatar` (6) | 2.7 | 2.9 | Drawings at accessibility sizes. Real drawing |
| 32 | `aMailMadeForTheDevicesWidthKeepsItsPhoneLayout` | 2.7 | 0.5 | `:1144`, a 1 s settle twice (signal) |
| 33 | `aMailCantHideFromTheHeight` (6) | 2.7 | 2.8 | 6 web loads, 100 ms polls |
| 34 | `aMailThatFitsStaysAtFullSizeWhenTheViewGetsWider` | 2.6 | 0.5 | `:1036` and `:1042`, 1 s settles (signal) |
| 35 | `theHeightShrinksWhenTheViewGetsWider` | 2.6 | 0.5 | `:1009` and `:1014`, 1 s settles (signal) |
| 36 | `reopeningTheThreadResetsTheReloadCount` | 2.5 | 3.0 | 5 content-process kills, `shows` polled every 100 ms (`:2054`) |
| 37 | `aRecipientWithNoHeldIconOrAtASharedMailboxShowsInitials` (Compose) | 2.5 | 2.5 | `RecipientAvatarTests.swift:184`, a 0.5 s negative, and drawings polled every 100 ms (`:374`) |
| 38 | `aBccWithTheCursorStaysWhenTheControlClosesTheRows` (Compose) | 2.4 | 2.6 | `until()` and `type()` as in 23 |
| 39 | `withTheCheckOffNothingRemoteLoads` | 2.4 | 2.5 | `:408`, 2 s "no connection" (negative) |
| 40 | `anInvalidBccStaysShownWithItsLineWhenTheControlClosesTheRows` (Compose) | 2.4 | 2.6 | As in 23 |

The nine tests whose settle times became the signal (1 to 4, 8, 10, 32, 34 and 35) took 106.2 and 107.3 s in main's two comparable jobs and 43.5 s in #283's. The tests whose waits are negative, WebKit's or drawing's moved with the host.

### 7.2 A web view for each test (2026-12-30, PILLAR-401)

WebKit's share, the second cause above, is a new content process for each new web view. Locally a new `MailWebPage` costs about 0.85 s to its first loaded page and a load into one already made about 10 ms. A shared configuration, data store or process pool still gives one process per view, at the same cost. `MailWebPageTests` made 129 views that load a page. It now shares one plain page and one with no tracker list, reset before each test, across the tests a new view proves nothing for: 70 of the 129 (decision 0183 has which, and why the rest stay new). The numbers below are from runs that also shared the reference view, which the review then took back to a new view for each of its 10 calls, since no reset makes a used one lay a page out as a new one does (0183, point 6). Locally, over the 287 tests both sides ran, `MailWebPageTests` went from 101.2 s to 72.4, 73.8 and 70.2 s in three runs, its 24 changed tests from 53.1 to 23.1, 23.9 and 22.6 s, and the hosted bundle from 290.6 to 261.6, 262.3 and 253.8 s: about 30 s, which projected to about 35 s on CI. Measured on the Mac Studio, one run each side, the 24 changed tests' sum fell from 54.66 s in main's job 163184789692 and 62.74 s in job 162852658606 to 25.04 s in the change's job 163131906446 (29.6 and 37.7 s less), and `MailWebPageTests`' suite time from 104.4 and 117.5 s to 77.4 s (27.0 and 40.1 s less). The hosted bundle's wall time went from 350.6 s (305 tests) and 357.0 s (302) to 334.3 s (296), but one run each side can't show the bundle's gain: the 256 unchanged tests all three ran took 26.8 s more in the after job than in main's, and main's jobs vary by 100 s (0183 has the table). In the suite a new view cost about 0.37 s, not the probe's 0.85 s for views made back to back, so 0176's "about 100 s" for WebKit's share was high: at that rate the hosted bundle's roughly 170 views came to about 60 s locally, and about half of that is cut here. Of the 40 tests in 7.1, these gained most:

| # in 7.1 | Test (cases) | Local before | Local after (A, B) |
|---|---|---|---|
| 6 | `misnestedPixelsMakeNoConnection` (8) | 11.3 | 5.1, 5.2 |
| 2 | `aMailThatCappingDoesntFitIsZoomed` (12) | 5.2 | 0.5, 0.5 |
| 19 | `theParsedMailsViewportIsRestored` (9) | 4.0 | 0.4, 0.5 |
| 3 | `anImagesSpaceIsHeldBeforeItLoads` (11), its reference view (new again since) | 7.8 | 5.2, 5.1 |
| 24 | `theWebViewIsAsTallAsAMailEndingIn` (7) | 3.0 | 0.3, 0.3 |
| 33 | `aMailCantHideFromTheHeight` (6) | 2.6 | 0.2, 0.3 |
| 10 | `aBoxTooWideForThePhoneIsCapped` (5) | 2.2 | 0.2, 0.2 |

What is left of WebKit's share: `anImagesSpaceIsHeldBeforeItLoads`, `everyOddMailRendersInTheWebView` and `MailImagesTests` make a view for each case's images, about 14 s on CI, which a Debug hook to give a page new images could share. The content-process tests, the two that count heights from a first load and those that prove something across pages keep theirs (0183). `KeptMailPagesTests`' 27 s is fixed waits and navigation, not views.
