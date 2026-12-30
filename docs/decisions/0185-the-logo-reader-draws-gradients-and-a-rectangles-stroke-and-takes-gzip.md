# 0185. The logo reader draws gradients and a rectangle's stroke, and takes a gzipped file

- **Date:** 2026-12-30
- **Source:** PILLAR-400 (goal: sender avatars), the follow-up that [0180](0180-the-logo-reader-takes-files-as-design-tools-export-them.md) names. The rules below are the loop's choice.
- **Extends** the lists under "The reader" in [0135](0135-a-companys-published-logo-comes-before-its-websites-icon.md), in [0156](0156-the-logo-reader-takes-arcs-smooth-curves-circles-transforms-and-opacity.md) and in 0180. All else there stays: a file with any part the reader doesn't know is refused whole, and every bound holds, with [0170](0170-a-logos-time-limit-counts-work-and-a-suspended-lookup-keeps-no-none.md)'s time limit.
- **Supersedes**, for a logo's file only, 0135's rule that a compressed answer is refused. Icons, pages and a mail's images still have to come as they are.
- **Adds a second exception** to [0174](0174-a-company-without-a-picture-is-looked-up-again-every-30-days.md)'s rule that a company with a picture isn't asked again: once more, with this update.

**Context.** Of 0156's 52 published logos, 8 were still refused: 4 for a gradient, 3 for stroke attributes and 1 because its server sends it gzipped, though the app asks for `identity`.

## What it also takes

| | Added |
|---|---|
| Elements | `linearGradient` (`x1`, `y1`, `x2`, `y2`), `radialGradient` (`cx`, `cy`, `r`, `fx`, `fy`), each number plain, in `px` or in percent; `stop` (`offset`, `stop-color`, `stop-opacity`) |
| On both gradients | `gradientUnits`, `gradientTransform` with the transforms of 0156, `spreadMethod`, and `href` or `xlink:href` as `#id` |
| `fill` | `url(#id)`, with an `id` as 0180 has it for a clip, and `rgb(r, g, b)` with whole numbers from 0 to 255 |
| On `svg`, `g` and shapes | `stroke` (`none` or a colour), `stroke-width`, `stroke-opacity`, `stroke-linejoin`, `stroke-linecap`, `stroke-miterlimit`, `stroke-dasharray`, `stroke-dashoffset` |
| On the root | `xmlns:` with any name, ignored. An element or attribute under that name still refuses the file |
| The file | gzipped, whether its server says so or not |

**Gradients** are drawn as SVG has them. The colour is worked out for each pixel at its centre. A gradient may take what it leaves out from another, one step and no more, so there is no ring. A vector or a radius of 0 gives the last stop's colour. A shape with no width or height has no gradient in parts of its box, so it isn't drawn.

Refused, because the versions of SVG or programs differ or rounding would show:

- a focus on the edge of the circle or outside it, or within half a percent of the edge;
- a gradient so small, so far away or so slanted that a pixel's place in it can't be told;
- a gradient with no stops of its own or of the one it names, and a reference to anything but one gradient in the file, also where nothing is drawn with it.

**A stroke is drawn only on a `rect`** with sharp corners and no dashes, since that is a larger rectangle less a smaller one. One of the 3 files strokes the edge of its background so. Where no stroke would show (no colour, a width of 0 or an opacity of 0), its attributes change nothing on any shape. Every other stroke that would show refuses the file.

What the others would take: a rectangle for each line of the outline, a wedge for each join in three kinds, a cap for each end in three kinds, dashes measured along curves, and more lines in curves whose stroke is wide. That is about as much code again as the gradients, for none of the 52 files.

**Gzip** comes in two ways:

- **With `Content-Encoding: gzip`,** `URLSession` unpacks the body, whatever the request asked for, and there is no public way to stop it. So the logos' transport lets such an answer through, and counts the bytes that come out. Any other encoding is refused as before.
- **Without it,** the body is the packed file. The reader unpacks it into a buffer of one byte more than the limit, and refuses it if that fills up or if the length at the file's end is another. It doesn't check the checksum.

**A body cut short.** 0174's count of the bytes against the declared length can't be made for the first way: `URLSession` gives no length for it, and the header has the packed one. Over HTTP/1.1 it still fails such a body itself, seen with a local server. Elsewhere, a cut file is one the reader refuses, and so is kept as none for 30 days.

## Bounds

| Bound | Value |
|---|---|
| Stops in one gradient | 128 |
| A gradient on a shape | counts as 7,680 of the file's 350,000 lines, so at most 45 shapes have one |
| A stroke | counts as 1,440 lines more than its own 8 |
| The unpacked file | 128 KiB, the limit of a plain one |

A gradient and a stroke count as lines because a row looks at each line once. So a row still does no more counted work than before, whatever the mix, and nothing changes for a file with neither. A search among 128 stops takes 8 looks for each pixel. A gradient's numbers are read once, where it stands in the file, not at each use.

**What `URLSession` unpacks** before the app can count it isn't bounded by the app. A file of 1 GiB packed to 1 MB came as one piece of 16 MB, about what 16 KB unpack to at most, after which the app ended it. The process peaked at 45 MB, against 13 MB before.

**Measured cost** (2026-12-30, an optimised build on the Mac Studio, load average 8 to 22). Of 22 hand-made files with gradients on many shapes, among many layers and many lines, the slowest took 0.29 seconds of processor time, against 0.30 for 0156's costliest file in the same runs, and 0.76 at background priority. Counted as 3,840 lines, a gradient made one file take 0.42 seconds, and 1.5 at background priority. No iPhone was measured.

**How close the drawings are.** Compared with WebKit and with resvg on about 10,000 random files, away from edges and hard steps between colours, no part of a pixel's colour was off from both by more than 24 of 255, but for one file whose gradient repeats within less than a pixel. Where only one of the two differs by more, it is mostly for these reasons:

- WebKit doesn't repeat or reflect a radial gradient, and draws nothing where a linear one has no length.
- The resvg used doesn't take `gradientTransform` from another gradient, and draws those much smaller than a pixel wrong.

## Coverage

**All 52 are read,** and the 44 that were before give the same drawing to the byte. The 8 match WebKit's drawing, but for the gzipped one, which was compared once unpacked by hand.

## Asked again with this update

As in 0180, with the same table and the same cost: each company without a picture starts a round, and each with an icon whose logo may have been refused has its record and file asked for once. The same migration runs a second time, after 0180's.

A company may be due both for its logo and for the larger icon of [0179](0179-a-small-icon-is-asked-for-at-180-pixels-and-a-tile-fills-its-circle.md). As 0179 has it, the logo comes first, in the same lookup, and the larger icon isn't asked for if there is a logo.

**In the circle,** 0179's rule for a tile holds for these drawings too. A logo with a gradient fills its circle only if the gradient is within the tile and one colour runs all along the edge. One whose gradient reaches the edge shows as it is.

**Alternatives.** A table of 256 colours for each gradient makes a pixel cheaper, but puts a hard step between two colours in the wrong place where the gradient is far longer than the drawing. Reading gzip only without the header would leave out servers that name it. A limit on the number of gradients alone would let their cost come on top of the most lines.

## Limits

- `fill` with a colour to fall back on, `fr`, `currentColor`, `stop` colours in a `style`, a gradient as a stroke, and a rounded `rect` are refused.
- A chain of three gradients is refused.

**Reopen if.** A real logo strokes another shape, has more than 45 shapes with gradients, or takes stops from a gradient that takes them from another.
