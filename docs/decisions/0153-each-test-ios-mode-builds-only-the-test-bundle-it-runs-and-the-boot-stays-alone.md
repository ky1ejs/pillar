# 0153. Each `scripts/test-ios` mode builds only the test bundle it runs, and the simulator's boot stays alone

- **Date:** 2026-12-28
- **Source:** Task PILLAR-345, one step toward Kyle's target in the session on 2026-12-28: "I don't see any reason why now that we have Mac Studio cache for Pillar builds, no UI tests and modules that can be tested on macOS, CI should be below 6 mins". Kyle's answer A to PILLAR-D156: "Keep only the no-UI scheme."
- **Changes:** nothing earlier. The boot keeps the place PILLAR-111 gave it and decision 0126 kept: alone, after the build for testing and the modules' tests. 0048 to 0051 and 0101 are unchanged.

**Context.** `build-for-testing` builds every test target in its scheme, and `-skip-testing` or `-only-testing` doesn't change that: tried on 2026-12-28 with Xcode 27.1, a `--no-ui` build from `Pillar` with `-skip-testing:PillarUITests` still compiled 138 tasks of `PillarUITests` and made `PillarUITests-Runner.app`. So `scripts/test-ios --no-ui`, which CI's `test-ios` job runs, built a UI test bundle it never runs.

**Choice.** `ios/project.yml` has two more schemes, `Pillar-NoUI` (the app and `PillarTests`) and `Pillar-UIOnly` (the app and `PillarUITests`). `scripts/test-ios --no-ui` runs every xcodebuild action from `Pillar-NoUI`, and `--ui-only` from `Pillar-UIOnly`; with no mode it uses `Pillar`, which has both. Nothing else uses the two schemes: the app is built, run, archived and checked for dead code from `Pillar`. The script's tests check each mode's scheme.

What it is worth: nothing a run can see on a cached build. With every cacheable task a cache hit, the build for testing took 34 s from `Pillar-NoUI` (job 161500459593, 655 cacheable tasks) and 34 s from `Pillar` (main's job 161490507684, 666). On a cold cache it saves the UI tests' compile, 11 cacheable tasks and their link, which no run here measured.

**Finding: the boot stays alone.** PILLAR-345 also tried booting the simulator beside other work, to take its 49 to 62 s off the job. Three placements were measured on the Mac Studio, one run each, against job 161403549786's 668 s:

| Placement | Job | Time | What it cost |
|---|---|---|---|
| Beside the builds | 161444265555 | 684 s | the build for testing and the Release build went from 61 and 77 s to 163 and 162 s |
| Beside the modules' tests from their start | 161500459593 | 646 s | the modules' build went from about 40 s to 163 s |
| Beside the modules' tests once their build had ended | 161612635401 | 707 s | the boot took 27 s; the modules' tests then took 212 s where they take 102 s alone |

None pays: for minutes after it boots, the simulator's own start-up work takes the VM's cores from whatever runs beside it, so the boot stays alone. The 22 s of the second placement is within what main's own runs vary by (647 and 666 s in jobs 161490507684 and 161494741283), and the third, which should have been the cheapest, was the slowest.

**Alternatives.**

- A test plan per mode, chosen with `-testPlan`. XcodeGen can't write a test plan, so the plans would be hand-kept JSON naming targets by their generated identifiers; two schemes are a few lines each in the spec XcodeGen already reads.
- Keep the second placement for its 22 s: one run, inside main's spread, with a core-count rule and an override to keep. Kyle chose against it in PILLAR-D156.

**Reopen if.** The CI VM gets more cores or a different simulator runtime, and a run shows a boot beside other work slowing it by less than the boot alone takes; or a cold-cache run shows the UI test bundle's compile worth measuring (proposed).
