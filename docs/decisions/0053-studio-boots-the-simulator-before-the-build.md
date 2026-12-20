# 0053. On the Mac Studio, `test-ios` starts the simulator's boot before the build

- **Date:** 2026-12-20
- **Source:** Kyle, in the agent loop's session on 2026-12-20. Asked "Which cuts may the loop take?", he chose the option "Boot before build on Studio", whose text was: "in `scripts/test-ios`, on the Studio only, start the simulator boot before the build so the boot and post-boot load run under the build (Cut's order); GitHub's runner keeps build-then-boot". Replan item PILLAR-144 quotes the question, the option and its text. For the edit to `.github/workflows/ci.yml`: Orca decision PILLAR-D41, answer A, 2026-12-19: "Yes: the `test-ios` job in `ci.yml`, for this goal". Task PILLAR-145, goal PILLAR-119.
- **Changes:** PILLAR-111's order (build for testing, then boot), described in `scripts/test-ios`, now holds on GitHub's runner and in local runs only. On the Studio the boot comes first. Decisions 0048 to 0052 hold as written.

**Context.** Goal PILLAR-119 wants CI's `test-ios` job under 240 s on the Mac Studio. PILLAR-141 measured it (its task comment of 2026-12-20 00:20 UTC). The largest phase was the simulator: `scripts/test-ios` built for testing, then booted a freshly created simulator, then xcodebuild waited before the first unit test.

| Studio job | build for testing | boot (`bootstatus -b`) | wait before the first unit test | build start to first unit test | job |
|---|---|---|---|---|---|
| A: 155988280188 (main f038665, GitHub's cache) | 56 s | 34 s | 69 s | 159 s | 321 s |
| B: 155997246227 (main df88caf, no cache) | 76 s | 45 s | 112 s | 233 s | 372 s |
| C: 155999108909 (PR 103, the Studio's cache) | 43 s | 35 s | 97 s | 175 s | 327 s |

On this Mac outside the VM the same wait was 11 to 12 s, so it is the VM's freshly booted simulator settling, not the tests. Cut's iOS job on the same Studio boots first and builds after, so its boot and the load after it run under its build.

**Choice.** `scripts/test-ios` reads a switch, `PILLAR_BOOT_FIRST`. With it set to `1`:

- before it starts the background Release build (`scripts/check-ios-launch --build`) and `xcodebuild build-for-testing`, it starts `xcrun simctl bootstatus <udid> -b` in the background and doesn't wait for it;
- after the build it waits for that boot to finish, and only then runs any test. A boot that fails stops the Release build and fails the run with the same message as before ("didn't finish booting");
- a failed build stops the boot and the Release build and returns the build's status; INT and TERM stop the whole test run, the boot in flight included, as before; the simulator it created is deleted.

Unset, or any other value, the script does what it did at main 2430edb: build, then boot, then wait. Both orders log when the boot starts, `built for testing in N s`, and `waited N s for the boot after the build`.

CI's `test-ios` job sets the switch on its "Build and test" step, and only on the Studio:

```yaml
        env:
          PILLAR_BOOT_FIRST: ${{ needs.runner.outputs.studio == 'true' && '1' || '' }}
```

This is the one edit to `ci.yml`, inside the `test-ios` job, and PILLAR-D41's answer covers it. The script doesn't read `RUNNER_NAME` or the Studio's labels: which runner a job is on stays written only in `mac-runner.yml` (decisions 0050, 0051), and `ci.yml` passes on the `runner` job's `studio` output.

**Why GitHub's runner keeps PILLAR-111's order.** On GitHub's 3-core `xcode-27` runner a booted simulator keeps the cores busy for minutes after its boot (load 300 to 500): the same build took 213 s before the boot and 733 s after it on run 49307690639. Booting first there would cost more than it hides. The Studio's VM has the cores to spare, and Cut runs in this order on it.

**What this leaves alone.** Goal PILLAR-64's PR 92 (PILLAR-113) slims the simulator and waits for it to go quiet; this only changes when the boot starts. Xcode's compilation cache (PR 91), the launch check's waits (`PILLAR_LAUNCH_WAIT`) and the number of xcodebuild invocations (PILLAR-146) are other tasks'.

**Numbers.** Three Studio `test-ios` jobs that ran this change's final `scripts/test-ios` and `ci.yml` and restored a Studio cache (`test-ios-macOS-studio-…`), against criterion 4 of PILLAR-145: build start to first unit test at most 130 s, `built for testing in` at most 65 s, the job under 300 s.

| Studio job | build for testing | wait for the boot after the build | build start to first unit test | job |
|---|---|---|---|---|
| pending: the pull request's CI runs | | | | |

The pull request's description has the three jobs beside A, B and C; this table is filled in from it before merge.

**Limits.** The tests that prove the order (`scripts/test-test-ios`, `scripts/test-ios.test.cjs`) use stand-ins for `xcrun` and `xcodebuild`; they can't show that the real xcodebuild builds as fast beside a booting simulator. Only the Studio's runs show that. A trusted pull request's `test-ios` runs on the Studio, so CI on the pull request doesn't exercise GitHub's order; local runs with the switch unset and the goal's fallback check after merge do.

**Reopen if.** The Studio's CI image ships a pre-booted or slimmed simulator (homelab decision PILLAR-D49 or PILLAR-D50), which may make the early boot moot; or the three jobs miss the numbers above.
