# Pillar's brand

The icon, colours, mark and wordmark the app uses. decision 0035 records why. The design canvas "Pillar — app identity" holds the drafts.

## Previews

Rendered from the catalogue's assets, not captured on a device.

![The default, dark and tinted icons](previews/icons.png)

![The launch screen in light and dark mode](previews/launch.png)

## Icon

`icon-light.svg`, `icon-dark.svg` and `icon-tinted.svg` are the sources of the three 1024 px icons in `ios/Pillar/Assets.xcassets/AppIcon.appiconset`. To change the icon, edit the SVGs and render each again at 1024 × 1024 with no alpha channel (the App Store refuses an icon with one), for example with `rsvg-convert -w 1024 -h 1024` and then flattening to RGB. The PNGs in the catalogue were made that way.

The Mac app's icon is made from the iPhone's: `scripts/make-mac-icon` draws `AppIcon.png` in Apple's Mac template (an 824 px rounded square with a margin and a shadow) and writes the sizes into `ios/PillarMac/Assets.xcassets/AppIcon.appiconset`. Run it after the iPhone's icon changes and commit what it writes. Decision 0160 says why it isn't a `.icon` file.

## Mark

The flat-capped pillar box, in 120 × 200 units. `PillarMarkDrawing` (in `ios/Modules/Sources/PillarUI/PillarMark.swift`) draws it, and the launch images `LaunchMark.svg` and `LaunchMark-Dark.svg` hold the same shapes. Change them together, or the splash jumps as it takes over from the launch screen. `SplashLayoutTests` checks that the launch image's size matches the splash's layout.

## Wordmark

"Pillar" set in Libre Caslon Display (SIL Open Font License 1.1), at 30 pt, converted to outlines. Only the outlines ship, in `Wordmark.imageset` and in the launch images, not the font.

## Colours

Brand colours, fixed in both appearances (`Brand` in `Theme.swift`):

| Name | Value | Use |
|---|---|---|
| Pillar Red | `#C41E2A` | The box's paint, the icon; in the interface, errors only |
| Cap Red | `#8E1520` | The cap |
| Ink | `#16181D` | Text, the slot, the base |
| Letter | `#F6F1E7` | The light background, text on red |
| Brass | `#9A7630` | The interface's accent, in the shades below |

Tokens, as colour sets with a light and a dark value (`Theme`):

| Colour set | Light | Dark | Use |
|---|---|---|---|
| `Background` | `#F6F1E7` | `#121317` | Window and list background; the launch screen |
| `Surface` | `#FFFDF8` | `#1C1E24` | Rows, sheets, compose |
| `TextPrimary` | `#16181D` | `#F6F1E7` | Senders, subjects, body |
| `TextSecondary` | `#5B5F68` | `#A3A6AE` | Previews, timestamps |
| `AccentColor` | `#7D5F22` | `#D4AE5E` | Links, toolbar icons, the unread dot; the app's accent |
| `TintFill` | `#C9A04A` | `#C9A04A` | Filled buttons, with `OnTint` labels |
| `TintPressed` | `#A8843A` | `#A8843A` | Pressed filled buttons |
| `OnTint` | `#16181D` | `#16181D` | Labels on `TintFill` and `TintPressed` |
| `Error` | `#C41E2A` | `#EC5A5F` | Errors and destructive actions |
| `Separator` | `#DAD5CC` | `#2C2F37` | Hairlines between rows |
| `Flag` | `#9A7630` | `#D4AE5E` | Flagged and starred mail; passes contrast for icons, not text |

Avatar circles take one of ten colours by the sender's address, the same in both appearances, with Letter initials. `InitialsAvatar.palette` holds them, and `InitialsAvatarTests` checks that each has a contrast of at least 4.5:1 with the initials. None is a red.

Controls are brass and red is kept for errors, so an error never looks like an ordinary button or link. Brass takes three shades because no one shade passes contrast everywhere: `#7D5F22` for text on the light backgrounds (5.3:1 on `Background`), `#D4AE5E` for text on the dark ones (8.1:1 on `Surface`), and `#C9A04A` behind Ink labels (7.3:1). The dark error red is lighter than Pillar Red because Pillar Red on the dark surface is below 4.5:1. The contrast ratios were worked out by hand from these values. Check them with a contrast tool before relying on one that is close to its limit.
