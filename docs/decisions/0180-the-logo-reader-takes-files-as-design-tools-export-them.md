# 0180. The logo reader takes files as design tools export them, and asks once more for the logos it refused

- **Date:** 2026-12-29
- **Source:** PILLAR-399 (goal: sender avatars). Kyle saw a company's picture in Apple Mail on iOS and not in Pillar. The rules below are the loop's choice.
- **Extends** the lists under "The reader" in [0135](0135-a-companys-published-logo-comes-before-its-websites-icon.md) and in [0156](0156-the-logo-reader-takes-arcs-smooth-curves-circles-transforms-and-opacity.md). All else there stays: a file with any part the reader doesn't know is refused whole, and every bound holds, with [0170](0170-a-logos-time-limit-counts-work-and-a-suspended-lookup-keeps-no-none.md)'s time limit.
- **Adds one exception** to [0174](0174-a-company-without-a-picture-is-looked-up-again-every-30-days.md)'s rule that a company with a picture isn't asked again: once, with this update.

**Context.** The company publishes a logo and the app fetched it, but the reader refused it for three things that a design tool writes when it exports an artboard. Its website refuses the app's requests, so that logo is the only picture there is.

## What it also takes

| | Added |
|---|---|
| A root with no `viewBox` | Read as if it were `0 0 width height`, if both are there, above 0, and plain numbers or in `px`. A `viewBox` that is there comes first, also one that refuses the file |
| Attributes whose name starts with `data-` | Ignored on every element, whatever they say |
| On `g` and shapes | `clip-path`, only as `url(#id)`, with an `id` of ASCII letters, digits, `-`, `_`, `.` and `:` |
| Elements | `clipPath`, with `clipPathUnits` absent or `userSpaceOnUse` |

**A clip is one rectangle.** A `clipPath` holds one shape of straight lines with four corners, opposite sides alike: a `rect`, a `path` or a `polygon`, with any `transform`. Anything else in one refuses the file, also if nothing uses it: a second shape, a group, a curve, a `clip-path` of its own. So clips can't form a ring.

**Wider than a rectangle that lies level,** because it costs nothing. The rectangle, or the group it cuts, may be turned or slanted. Whatever the transforms, it has no dents, so each row of pixels has one stretch inside it, between two of its four sides.

**What it names.** The `clipPath` may come before or after its use. The file is refused if there is none, if the `id` is another element's, or if two elements have it. The clip's units are those of the element that names it, with that element's own `transform`, as SVG has it. The system's own SVG renderer leaves that `transform` out, so it isn't the measure for that case.

**How it is drawn.** For each row, the app works out the columns each clip leaves open, within those of the clip around it, and fills only these. A pixel is in or out by its centre, as for a shape.

## Bounds

No bound is new. A clip's rectangle, and each use of one, counts its lines among the file's 350,000, and its corners must be within 0135's reach once the clip is placed where it is used. Each use is a check of the time limit. Names are compared as bytes.

**Measured cost** (2026-12-29, an optimised build on the Mac Studio, other work running, load average about 25). Of 3 hand-made files and 286 random mixes of clips, groups, faint shapes and far curves, the slowest took 0.30 seconds, and 0156's costliest file 0.31. The hand-made ones took 0.20 to 0.29 at background priority. One peaked at 50 MB. No iPhone was measured.

## Coverage

Of the 52 published logos of 0156, 44 are read, as before, and each gives the same drawing to the byte. None of the other 8 was refused for what is added here. The company's file from the context is read. So the files known to need this are few, but each such company had no picture at all.

**Gradients and strokes stay refused.** Of the 8, 4 use linear gradients, 3 have stroke attributes and 1 is served compressed. Kyle waits for the first part, and gradients would make it long to review:

- **Gradients** need the references of this record, stops, two kinds of units, a gradient that takes another's stops, and a colour for each pixel, which changes what a row can cost.
- **Strokes** need the outline of a line with a width: joins, ends, limits on both, and curves offset to each side, all within the bounds. One of the 3 files only sets a width and paints no stroke. One strokes the edge of its background.

## Asked again with this update

A logo the reader refused is kept as "none", like that of a company that publishes none. The migration asks again:

| What the phone knows of the main domain | With this update |
|---|---|
| No picture | A new round at once, as 0174's update gave: up to three lookups, each asking for all of it |
| An icon, and no logo, though DNS never said there was no record | **The logo's record and its file, once.** Whatever comes of it, the inbox asks no more, and the icon stays until there is a logo. If the request got no answer, an open asks again, at most once a day until there is one (0174) |
| An icon, and DNS said there was no record | Nothing |
| A logo, or an icon and a logo not known yet | Nothing |

**What it costs.** Each company in the inbox without a picture sees up to a first run's requests, and those with an icon and a record see one, for the file, and one more on each day an open asks again. A record that names no file, or a file that is gone, is asked for again too, since the store can't tell these from a refused file.

**Alternatives.** Taking any shape as a clip needs a mask for each, with a cost of its own. Ignoring a clip as large as the drawing and refusing every other is simpler, but it needs the same reading of the rectangle, and refuses clips that cut. Keeping why a logo was refused would spare the requests next time. It doesn't help for those kept already.

## Limits

- A company that was once without a record, then published a logo that was refused, and that has an icon, isn't asked again. Nor is one with an icon whose logo couldn't be looked up; an open asks for that one (0174).
- `clip-path='none'`, a `transform` on a `clipPath` itself, `clip-rule` on any element, and quotes in `url()` are refused.

**Reopen if.** Gradients or strokes are to be read, or a real logo has a clip of another shape.
