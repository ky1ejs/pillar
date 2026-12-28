# 0160. The Mac app's icon is an asset catalogue set made from the iPhone's by a script, with an ICNS that holds the 1024 px image

- **Date:** 2026-12-28
- **Source:** Orca task PILLAR-376, found in PILLAR-283. The choices are the task author's, not Kyle's. Fills in [0125](0125-a-native-mac-app-joins-pillar-on-shared-modules.md) and [0127](0127-mac-builds-reach-kyle-through-testflight-with-the-iphone-apps-bundle-id.md); the brand is [0035](0035-app-identity-and-splash.md)'s.

**Context.** The Mac app had no icon. App Store Connect refuses a Mac package without one (ITMS-90236, "Missing required icon"), and only at the upload, which `scripts/testflight upload mac` reaches last. macOS gives an app icon no shape of its own, unlike the iPhone's: the image carries its rounded outline, its margin and its shadow.

**Choice 1: an `AppIcon.appiconset` with the `mac` idiom, every size from 16 pt to 512 pt @2x, drawn from the iPhone's icon.** `scripts/make-mac-icon` reads `ios/Pillar/Assets.xcassets/AppIcon.appiconset/AppIcon.png`, which is full-bleed, and draws it in Apple's template: an 824 px superellipse in a 1024 px canvas, a 100 px margin, a shadow 12 px down with a 28 px blur. Each of the seven sizes is drawn from the source on its own. The script is Core Graphics in a Swift script, so it adds no dependency, and is run by hand when the iPhone's icon changes, as `docs/brand/README.md` says. The mark, the colours and the proportions are the iPhone's; nothing new is drawn.

**Choice 2: the asset catalogue set, not Icon Composer's `.icon`.** A `.icon` file with the iPhone's image as its one layer compiles with Xcode 27.1's `actool`, and macOS would mask and light it. But what it makes for older readers, `AppIcon.icns`, held only 16, 32, 128 and 256 px images, and the ICNS is what App Store Connect is reported to read for the 512 pt @2x image. A `.icon` also needs a hand-written `icon.json`, since Icon Composer is an app. The catalogue set puts the 1024 px image in `Assets.car`, and a script phase makes the ICNS (Choice 3).

**Choice 3: a script phase makes `AppIcon.icns` again.** With `MACOSX_DEPLOYMENT_TARGET` 27.0, `actool` writes `AppIcon.icns` with sizes up to 256 px only, and keeps the 512 pt images in `Assets.car`. `PillarMac`'s post-build script in `ios/project.yml` builds an `.iconset` from the catalogue's PNGs and runs `iconutil -c icns` over `actool`'s file, after the resources are copied and before the app is signed. The script sandbox allows it only what it declares, so each file is declared.

**Choice 4: `scripts/test-mac` checks the Release app's icon.** `Info.plist` has `CFBundleIconFile` and `CFBundleIconName`, the ICNS it names exists and its 512 pt @2x image is 1024 px wide, and `Assets.car` holds a 1024 px image of that name. CI's `test-mac` job runs it on every change to the Mac app, before any upload. `scripts/test-test-mac` shows each missing piece fail it.

**Alternatives.** A `.icon` file alone: see Choice 2. The iPhone's image as it is, in a catalogue set: a square with no margin, which Finder and the Dock show larger and sharper-cornered than Apple's own icons. A committed `AppIcon.icns`: a second binary to keep in step with the catalogue.

**What it costs.** Two copies of the artwork (the iPhone's and the Mac's PNGs) that must be made again together, by hand. The superellipse is close to Apple's continuous corner, not the same curve. On macOS 26 and later the system may still frame an icon that isn't a `.icon` file.

**Reopen if (proposed).** App Store Connect accepts a Mac package with only what `actool` makes, which makes the script phase needless; or Kyle wants the Tahoe look, which takes a `.icon`.
