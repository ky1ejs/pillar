# 0024. Dependency: XcodeGen

- **Date:** 2026-12-11
- **Source:** AGENTS.md and `.loop/settings.md` (approved dependencies); FOUNDING.md, "Defaults the loop uses"; `ios/project.yml`; `scripts/test-ios`

**Context.** The engineering rules say to generate the Xcode project rather than commit it. The founding doc allowed an XcodeGen or a Tuist spec.

**Choice.** XcodeGen generates the project from `ios/project.yml`, and no `.xcodeproj` is committed. On CI (`CI=true`), or with `PILLAR_FETCH_XCODEGEN=1`, `scripts/test-ios` always downloads release 2.44.1 and checks it by SHA-256. Otherwise it uses the `xcodegen` on `PATH` (`scripts/test-ios`, the XcodeGen section). The spec sets `settingPresets: none` and every build setting itself.

**Reason.** A generated project has no merge conflicts and reads well in review. Presets are off because some packagings of XcodeGen ship without them and silently drop their defaults, so a local XcodeGen and CI's would generate different projects. Why XcodeGen rather than Tuist: reason not recorded.

**Alternative.** Tuist, which `FOUNDING.md` ("an XcodeGen or Tuist spec") and the engineering rules both allow.

**License.** MIT (`gh api repos/yonaskolb/XcodeGen/license`, checked 2026-12-12).

**Reopen if.** (proposed) XcodeGen stops being maintained, or the app needs something only Tuist does.
