# Pillar's brand

The icon, colours, mark and wordmark the app uses. decision 0035 records why. The design canvas "Pillar — app identity" holds the drafts.

## Previews

Rendered from the catalogue's assets, not captured on a device.

![The default, dark and tinted icons](previews/icons.png)

![The launch screen in light and dark mode](previews/launch.png)

## Icon

`icon-light.svg`, `icon-dark.svg` and `icon-tinted.svg` are the sources of the three 1024 px icons in `ios/Pillar/Assets.xcassets/AppIcon.appiconset`. To change the icon, edit the SVGs and render each again at 1024 × 1024 with no alpha channel (the App Store refuses an icon with one), for example with `rsvg-convert -w 1024 -h 1024` and then flattening to RGB. The PNGs in the catalogue were made that way.

## Mark

The flat-capped pillar box, in 120 × 200 units. `PillarMarkDrawing` (in `ios/Pillar/Brand/PillarMark.swift`) draws it, and the launch images `LaunchMark.svg` and `LaunchMark-Dark.svg` hold the same shapes. Change them together, or the splash jumps as it takes over from the launch screen. `BrandAssetsTests` checks that the launch image's size matches the splash's layout.

## Wordmark

"Pillar" set in Libre Caslon Display (SIL Open Font License 1.1), at 30 pt, converted to outlines. Only the outlines ship, in `Wordmark.imageset` and in the launch images, not the font.

## Colours

Brand colours, fixed in both appearances (`Brand` in `Theme.swift`):

| Name | Value | Use |
|---|---|---|
| Pillar Red | `#C41E2A` | The box's paint, the tint |
| Cap Red | `#8E1520` | The cap, pressed and destructive states |
| Ink | `#16181D` | Text, the slot, the base |
| Letter | `#F6F1E7` | The light background, text on red |
| Brass | `#9A7630` | Flags and stars, icons only |

Tokens, as colour sets with a light and a dark value (`Theme`):

| Colour set | Light | Dark | Use |
|---|---|---|---|
| `Background` | `#F6F1E7` | `#121317` | Window and list background; the launch screen |
| `Surface` | `#FFFDF8` | `#1C1E24` | Rows, sheets, compose |
| `TextPrimary` | `#16181D` | `#F6F1E7` | Senders, subjects, body |
| `TextSecondary` | `#5B5F68` | `#A3A6AE` | Previews, timestamps |
| `AccentColor` | `#C41E2A` | `#EC5A5F` | Links, toolbar icons, the unread dot; the app's accent |
| `TintFill` | `#C41E2A` | `#C41E2A` | Filled buttons, with `OnTint` labels |
| `TintPressed` | `#8E1520` | `#8E1520` | Pressed buttons, destructive confirms |
| `OnTint` | `#F6F1E7` | `#F6F1E7` | Labels on `TintFill` |
| `Separator` | `#DAD5CC` | `#2C2F37` | Hairlines between rows |
| `Flag` | `#9A7630` | `#D4AE5E` | Flagged and starred mail; passes contrast for icons, not text |

The dark accent is lighter than Pillar Red because Pillar Red on the dark surface is below 4.5:1. The contrast ratios were worked out by hand from these values. Check them with a contrast tool before relying on one that is close to its limit.
