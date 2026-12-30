# 0179. An icon whose address sets a small size is asked for at 180 pixels, and a tile fills its circle

- **Date:** 2026-12-30
- **Source:** PILLAR-398 (goal: sender avatars), from Kyle's answer to PILLAR-D168 on 2026-12-30, on the build with 0174: "It works now! But it's very blurry, and images like [a large network's] went to a worse version". The name he gave is left out here. Where the answer leaves a detail open, this is the loop's choice.
- **Supersedes,** in [0161](0161-a-companys-home-page-is-read-for-its-icon-as-a-last-resort.md): "The address is used as the page gives it", with its two sentences on the size, and the most requests a lookup makes.
- **Supersedes,** in [0174](0174-a-company-without-a-picture-is-looked-up-again-every-30-days.md), for small icons from a home page only: "Companies with a picture [...] keep their rows as they are" and "Never asked again". Such an icon is looked for again, once with the update, and on up to two more days where the larger size got no answer.
- **What stays.** A company's first round has three days at most and each later one a single day (0157, 0174), now for its small icon and the larger one together. So do the limits on a request, the order of the pictures, and the 120 pixels a side that are kept (0106).

**Context.** Two things were found, with the app's own code and the real files:

- **Blurry.** Two shops' home pages name their icon at 32 by 32 pixels, in an address like `...?crop=center&height=32&v=7&width=32`. A 40-point circle has 120 pixels a side. The same address with 180 gave 180 by 180, and with 512 the file's own 270.
- **The worse version.** The company's main domain has no icon, so its published logo shows. That is a blue tile with rounded corners, inset in a clear square, with a tiny trademark sign beside it. In the white circle it was a blue square with cut corners and white around it. What showed before isn't known.

## The size

- **Which addresses.** An icon that a home page names, whose query has `width`, `height`, `w` or `h` with a whole number from 1 to 179. Each such number becomes 180, and nothing else changes. Only digits count: `32px`, `32.0`, `-32`, `0` and an escaped number stay.
- **Which names.** `width` and `height` are what the two shops' system uses, and `w` and `h` what common image servers do. `size` is left out: it often names a choice (`size=2`, `size=small`) and not pixels, and the task is about a width or a height. Names count in lower case only.
- **180** is the size the shops have ready for a phone's home screen, and more than the 120 that are kept.
- **Then the address as the page wrote it,** if the larger one gives no picture for whatever reason: an error, no answer, or a file the app refuses. An address may be signed, and then a changed one is refused. So an icon costs one request more at most, to the same host and on the same terms. With no connection the second isn't made.
- **What counts as failed.** Only the page's own address says whether an icon can be had, for 0161's three days.
- **A small icon for want of an answer.** If the larger address got no answer (the network or the site failed, or the app was left, 0170) and the page's own gave an icon under 120 pixels, that icon is kept and shows. The larger one is looked for again as below, on three days in all, that of the icon included. Those that still fit in the three days of the company's first round come on the days after. The others wait for the later rounds, one in each, 30 days apart. So if the small icon came on the round's third day, the larger one is asked for 30 days later. A "no" from the site settles it, unless the app was left meanwhile.
- **The most requests.** With every redirect, a lookup before an open makes at most 28 requests to the main domain, where 0161 had 20, and a walk after one at most 60, where it had 52. The usual icon costs what it did.

## The icons already kept, once

- **Which.** An icon that an earlier version took from a home page and that is under 120 pixels on its longer side. The migration marks those from a page in `homePage.largerIconTries`. The size is only in the file, so the app reads that when the lookup starts, and asks nothing for a large one.
- **When.** At the company's next lookup: the first sync with its verified mail in the inbox, or the next open of its mail. It asks for the home page and then the icon. It asks for neither usual path, and for no logo unless that is due (0180), which then comes first. A company that shows a logo isn't asked.
- **What replaces it.** Only a picture with more pixels. The old one shows until that is on disk. Whatever else comes, it stays.
- **Once.** Any answer ends it. If there is none, because the network or the site failed, the app was left (0170) or the mail that led to the lookup was archived meanwhile, it is made again at the next lookup a day or more later, three times in all.

## The tile

A picture is a tile only when that is certain. A tile that is missed shows as before, and a picture wrongly taken for one could lose a part. So the app paints over only what it can name: the white around the tile, the tile's own smoothed edge and one tiny mark.

`TilePicture` decides it from the pixels as the white circle would show them, so clear counts as white. The tile's colour is the most common one that isn't white. A picture is a tile when all of this holds:

| What | The rule | What it leaves out |
|---|---|---|
| Size | At least 96 pixels on its longer side | A small icon, where the pixel or two of a smoothed edge could be a calendar's tabs or a border |
| Inset | White or clear on all four sides, and the tile at least half as wide as the picture | A picture that fills its square |
| Shape | A square, give or take a tenth, whose corners are all rounded alike and lack at most 8% of it. No pixel is more than about 1.4 of 96 off that shape | A circle, which lacks 21%, a folded or cut corner, a notch, a drawing cut out to the edge |
| One colour | At least 60% of it has the colour, and along its edge the colour is even | A ring, a thin frame, a gradient |
| Around it | Only its smoothed edge, two pixels wide and paler further out, and one mark that doesn't touch it and fits in an eighth of the picture's side | A border, a shadow, a badge on its corner, a name under it |
| On it | Something is drawn on it, and the largest part of that is no plain rectangle | A plain square, which would be a blank disc, one with a drawing too close to its colour to tell, a thick frame, a heavy letter with square holes |
| Strength | The colour has a channel under 215 of 255 | A pale tile, which hardly differs from white |

- **What shows then** is the tile's colour from its edge out over the whole circle. The rest of the tile stays pixel for pixel, at the place and size it had. Enlarging the tile to the circle would put a letter near its corner under the circle's edge.
- **Any other picture** is drawn as before, from the same image.
- **Where.** As a picture is read from disk, off the main thread. Rows that need it at the same time share one read, and the result is kept in memory for later ones. So it covers logos and icons, a row, a thread and compose, light and dark, and the pictures already on the phone, with no request. The file on disk stays as it came, so a later change of the rule needs no request either.
- **Cost.** It looks at no more than 120 by 120 pixels, each a fixed number of times: 0.0001 to 0.0013 seconds for each of 29 real files, in an optimised build on the Mac Studio.

## What the site learns

Nothing new from the size: the request goes to the host that the page named, right after the page. The one lookup after the update tells a company whose icon was small that someone at the user's IP address uses Pillar then, as 0174's does.

**Alternatives.** Asking for the size exactly as large as needed, 120, is a size fewer sites have ready. Asking for the address as written first would leave a 32-pixel picture to compare, and cost two requests each time. Scaling every logo up would crop those that fill their square. Drawing the tile in the view would repeat the work or need the answer carried to each view.

**Limits.**

- A size in the path (`/32x32/`), under another name (`size`, `sz`, `resize`) or in a script stays, and so does its icon's.
- If the larger address gets no answer on three days and the small one works, the small icon is kept until sign-out.
- A site that stretches its file to the size asked for gives a large, blurry icon.
- A tile in a picture under 96 pixels, in a gradient, with a shadow or with a border shows as before. So does one whose drawing covers more than two fifths of it, reaches its edge or is mostly a plain rectangle, such as a letter I without serifs. A pale border of up to about 2 pixels can't be told from a smoothed edge, and goes.
- A heavy letter with a square outline and a round hole counts as a tile and fills the circle.

**Reopen if.** Icons at other sizes or names look coarse, or a picture is taken for a tile that isn't one.
