# 0035. The app's identity: a pillar box icon, brass controls with red kept for errors, and a splash that posts a letter

- **Date:** 2026-12-13
- **Source:** The owner's request of 2026-12-13 to put the design canvas "Pillar — app identity" (icon, splash screen, colour scheme) in the app, supporting light and dark mode, with "a little cute animation for the splash screen and loading indicator of the letter going in the box". His notes on the canvas: the first mark's domed top looked like a top hat, pillar boxes don't usually have a dome, and the splash's pillar box should be small but easy to see.

**Context.** The app had no icon, a generated blank launch screen, system colours and a `ProgressView` while the sign-in starts. FOUNDING.md's NFR-1 (proposed) asks for a cold launch to a usable inbox in under a second.

**Choice.**
- The icon is a close crop of a pillar box front: cap, slot with a letter going in, plate, black plinth. It ships as an asset-catalogue icon with default, dark and tinted versions (`docs/brand/icon-*.svg` are the sources).
- Colours are colour sets in `ios/Pillar/Assets.xcassets`, each with a dark value, read through `Theme`. `docs/brand/README.md` lists them.
- Controls are brass: `AccentColor` (the app's accent) for links and icons, `TintFill` with Ink labels for filled buttons. Pillar Red stays in the icon, the mark and the splash, and in the interface means an error or a destructive action (`Error`). Red was the accent at first; the owner switched on 2026-12-13 after a friend pointed out that a red accent makes errors hard to tell apart.
- The mark is a flat-capped pillar box with a black base, drawn by `PillarMarkDrawing` in the same units as the launch image. There's no dome and no royal cypher.
- The launch screen is `UILaunchScreen`: the `Background` colour and the `LaunchMark` image. `SplashView` then draws the same mark and wordmark in the same place and posts a letter into the slot. Once the sign-in has started, the splash goes as soon as no letter is mid-fall and the first one is in (`SplashGate`), so it waits at most `LetterDrop.fall` (0.5 s) and never cuts a letter off.
- The same mark posts letters on the sign-in screen while a sign-in is under way. It stays still under Reduce Motion and under UI tests.

**Reason.** The owner asked for these, and chose brass controls so red can mean an error. A still launch screen that matches the splash's first frame is the only way iOS allows a launch animation without a jump. Waiting for the falling letter to land keeps the animation from being cut off. Half a second at most leaves NFR-1's proposed second within reach, since the inbox doesn't exist yet to measure.

**Reopen if.** (proposed) A cold-launch measurement against NFR-1 shows the splash wait pushing launch past the target; then drop the wait, or shorten `LetterDrop.fall`. Also reopen if Icon Composer (`.icon`) support lands in XcodeGen and the icon should gain Liquid Glass layers.
