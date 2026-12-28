# 0156. The logo reader also takes arcs, smooth curves, circles, transforms and opacity, and an ASCII file that names another encoding

- **Date:** 2026-12-28
- **Source:** PILLAR-294 (goal: sender avatars), from Kyle's answer to PILLAR-D115, option A. The encoding rule is the loop's answer on that task, of the same day. Kyle named Apple among the companies whose logo is missing.
- **Extends** the lists and bounds under "The reader" in [0135](0135-a-companys-published-logo-comes-before-its-websites-icon.md), and replaces its measured cost. The rest of 0135 stays: a file with any part the reader doesn't know is refused whole.

**Context.** Of the nine logos PILLAR-D115 names, several use smooth curves, one uses arcs, and Apple's says it is in ISO-8859-1. 0135's reader refuses each of these.

## What it also takes

| | Added |
|---|---|
| Path commands | S, T, A, in both cases. An arc's two flags may stand against the next number |
| Elements | `circle` (`cx`, `cy`, `r`), `ellipse` (`cx`, `cy`, `rx`, `ry`), as numbers or in `px` |
| On `g` and shapes | `transform`: a list of `matrix`, `translate`, `scale`, `rotate` |
| On `svg`, `g` and shapes | `opacity`, `fill-opacity`, as a number. One below 0 counts as 0, one above 1 as 1 |
| `fill` | the names of CSS's 16 basic colours, in lower case |
| Encoding named in the XML declaration | `iso-8859-1`, `us-ascii`, in any case, if every byte of the file is ASCII |

Refused where versions of SVG or programs differ: an `ellipse` with only one radius, a percentage as an opacity, and more than one comma between transforms.

**Arcs.** As SVG 1.1's appendix F.6 has it: a radius of 0 makes a line, radii too small to reach grow in proportion until they do, a negative one counts as positive, and an arc that ends where it began draws nothing. Points on an arc are worked out from where it starts, not from its centre, so an arc with a radius of 10³⁰⁰ is still drawn right, as a line.

**Opacity on a group fades the group as a whole.** Its shapes are drawn on a layer of their own, which is then put on what is below, so a shape hidden behind another in the group stays hidden. A group with one shape in it needs no layer. Colours are kept as floating-point numbers until the drawing is done, so many faint layers don't lose anything to rounding. At most 32 rows of pixels are held for layers, since the app draws all shapes one row at a time.

**Encoding.** 0135 asks for UTF-8 so that the bytes the app checks mean the same to the parser. That still holds. An ASCII byte is the same character in ISO-8859-1, US-ASCII and UTF-8, so a file of only those can be read one way. The check is on the bytes, before the parser gets any. The app removes the declaration, as it always has, so the parser takes the file as UTF-8 whatever it said. With either name and any byte over 0x7F, a byte order mark's too, the file is refused, and so is every other name.

## Bounds

0135's stay. These are new, since a `T` needs half as many numbers for a curve as a `Q`, and a circle needs none:

| Bound | Value |
|---|---|
| Lines all the file's shapes are drawn as | 350,000. 10,000 numbers of `Q`, 0135's costliest, are 320,000 |
| Lines one arc is drawn as | 128 for each quarter turn |
| A transform, after each function and with all those around it | finite, with an inverse, and all the parts added up for the origin, each counted as positive, within 100 million times the drawing's side. The same bounds a point's, so large parts that cancel refuse the file |
| Time | 2 seconds as before, now also checked at every transform, and at every row of each group drawn as a layer |

The third is there because adding a small number to a huge one loses the small one: a file that moved a shape very far and then back would be drawn in the wrong place. 0135's limit on how far a point may be holds for every point of an arc.

**Measured cost** (2026-12-28, an optimised build on the Mac Studio, other work running, load average about 10). The costliest file found has 320,000 lines of far curves under 33 stacks of 29 groups within each other, each a layer. It takes 0.27 to 0.28 seconds, and 0.62 to 0.90 at background priority. Its process peaked at 48 MB, against 18 MB for one that reads a small file. It came from 29 hand-made hostile files and 700 random mixes of shapes, groups and curves. With the Mac at a load average near 40, one of the mixes took 0.71 seconds. No iPhone was measured.

**How close the drawings are.** Of 700 random drawings for each of S, T, A, all commands, circles, ellipses and transforms, in both fill rules, no part of a pixel's colour was off by more than 67 of 255 from the system's own SVG renderer. The tests allow 64, on fixed drawings. That renderer can't be the measure for opacity within opacity. It fades a faded shape in a faded group twice, and multiplies a `fill-opacity` with its group's, where SVG has it replace the group's. Those are compared with CoreGraphics' transparency layers, and with values worked out by hand.

## Coverage

Measured 2026-12-28 on 85 well-known domains: 52 named a file that was served, and 44 of those are read, all nine of PILLAR-D115's among them. For each file refused, the first thing that refused it:

| Refused by | Files |
|---|---|
| A gradient (`linearGradient`) | 4 |
| A stroke attribute (`stroke`, `stroke-width`, `stroke-miterlimit`, `stroke-linejoin`) | 3 |
| Served compressed with gzip, which the fetch refuses too (0135) | 1 |

Gradients and strokes stay refused here. The loop decides on each as a follow-up.

**Alternatives.** Fading each shape of a group on its own is simpler, and wrong wherever two overlap. Refusing `opacity` on a group with more than one shape is right too, but refuses sound files for a layer's worth of code. Converting ISO-8859-1 to UTF-8 would take more files, and no logo measured needs it.

**Reopen if.** Gradients or strokes are to be read, or a logo is drawn wrong.
