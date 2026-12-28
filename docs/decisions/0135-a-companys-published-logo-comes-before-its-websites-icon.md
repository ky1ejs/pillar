# 0135. A company's published logo comes before its website's icon, read by a strict SVG reader of the app's own

- **Date:** 2026-12-27
- **Source:** PILLAR-292 (goal: sender avatars), from Kyle's answer to PILLAR-D115, option A, "Published logos, before opening": "Pillar looks up the published logo, then the website icon, at the main domain of each verified sender in the inbox."
- **Supersedes** the alternative in [0106](0106-domain-icons-come-once-from-the-senders-own-domain.md) that sets BIMI aside. Adds a step before the lookup of [0131](0131-a-companys-main-domain-is-asked-for-its-icon-first.md). 0106's limits on a request, 0131's order of hosts and [0099](0099-domain-icons-wait-for-an-opened-mail-that-gmail-verified.md)'s rules on who counts as verified stay.

**Context.** Many companies publish a logo for mail apps, through a standard called BIMI: a DNS record at the company's domain names an SVG file. Of 14 well-known companies checked for PILLAR-D115, 9 do, and 3 of those give the app no icon through their website. An SVG file from any host is untrusted input, in a format that can hold scripts, links and other files.

**Not live yet.** The record comes from a source behind the protocol `CompanyLogoRecords`. The live app has none until the DNS lookup is built (PILLAR-293), so it looks for no logo and stores nothing about one. What starts a lookup is unchanged: opening verified mail.

## The lookup

- **First the logo, then the icon.** For a sender's main domain the app reads the record and fetches the file it names. A usable logo settles the main domain: neither its icon paths nor any host below it is asked.
- **No logo is an answer.** That is no record, a record that names no file, a URL that may not be asked, an answer other than a 200 or a 5xx, or a file the reader refuses. The icon is asked for at once.
- **Not knowing doesn't hold up the icon.** If the record can't be read or the file's host can't be reached, the icon is asked for now, and the logo again after a day at the earliest. Losing the connection ends the lookup, as in 0106.
- **Once.** The answer, a logo or none, is kept in the table `companyLogo` until sign-out. A main domain whose icon is already on the phone is still asked for its logo, once.

**The file's URL.** Only https with no port, user or password, at a public host name that is neither on `TrackerHosts.txt` nor under a name on it. An IP address is refused. So is a name whose top-level domain isn't on the bundled Public Suffix List ([0109](0109-domain-icons-walk-up-to-the-companys-main-domain.md)), or is `arpa` or `onion`, since any domain's record could otherwise point the app at a device on the phone's own network, such as `printer.local` or `nas.mynet`. An icon's host isn't checked against the list this way: it is the domain of a sender that passed DMARC, which Gmail found in public DNS. The host may belong to anyone, since companies keep logos on services such as CloudFront.

**The request** is 0106's, with the same headers and 10 seconds. At most 128 KiB is read, and a compressed answer is refused. At most 3 redirects are followed, only to a host with the same main domain as the URL the record names. A host that is itself a public suffix, such as `s3.amazonaws.com`, may not redirect.

**What the file's host learns.** That someone at the user's IP address asked for this company's logo at that moment, and what every request carries (0106). It is asked once. It may be a third company, such as Amazon for a file on CloudFront.

## The reader

`CompanyLogoFile` takes what it knows and refuses the whole file for anything else. It never skips a part it doesn't know, since that would show a wrong logo.

| | Taken |
|---|---|
| Elements | `svg` as the root only, `title`, `desc`, `defs`, `g`, `rect`, `polygon`, `path` |
| Attributes on any element | `id`, `class`, `xml:space`, none of them used |
| On `svg`, `g` and shapes | `fill`: `none`, `#rgb`, `#rrggbb`, `black`, `white`; `fill-rule`: `nonzero`, `evenodd` |
| On `svg` | `xmlns`, `viewBox`, both needed; `xmlns:xlink`, `version`, `baseProfile`, `x`, `y`, `width`, `height`, none of them used |
| On shapes | `d`; `points`; `x`, `y`, `width`, `height`, as numbers or in `px` |
| Path commands | M, L, H, V, C, Q, Z, in both cases |

So a script, a link, an image, a style, an animation, an event handler and every `url(` refuse the file. A drawing with nothing to see on white is no logo either.

**XML.** The system's `XMLParser` reads the elements, but it handles a DOCTYPE and its entities by its own rules. So the app checks the bytes first and gives the parser neither. A DOCTYPE, an entity declaration, a CDATA section, a processing instruction or an encoding other than UTF-8 refuses the file, also where it stands in a comment. An entity nobody declared is an error of the parser's, which refuses the file too. So does a character outside ASCII in a name, or in any attribute's value but an `id` or `class`: comparing or hashing one long run of combining marks as a Swift `String` took up to 5.4 seconds, with no check of the time in between.

**Bounds.**

| Bound | Value |
|---|---|
| Bytes | 128 KiB |
| Elements | 2,000 |
| Nesting | 32 |
| Numbers in all paths and polygons, each `z` counted as one | 10,000 |
| Characters in one number | 40 |
| Lines one curve is drawn as | 128 |
| Distance of a point from the drawing's corner | 100 times the drawing's side |
| Time | 2 seconds, checked at every element and path command, and at every row of pixels each shape fills |

The nine logos of PILLAR-D115 are at most 7.9 KB, which can't hold more than about 4,000 numbers.

**Why the app fills shapes itself.** Nothing can stop the system while it fills a shape, and what a fill costs depends on the shape. One path of 6,000 numbers whose curves cross each other took it 25 seconds. With each curve split into 16 lines and no smoothing, nearly flat curves on top of each other still took it 3.8 seconds. So the app draws each curve as lines and fills them itself, on a canvas of 480 by 480 pixels, which is then averaged down to 120 by 120. A pixel is filled if its centre is inside. For each row a shape spans, the app looks at each of its lines once and writes each pixel at most once, so no arrangement of the lines costs more, and the time is checked at every row.

**Curves.** A curve gets as many lines as it needs to stay within a sixteenth of a drawing's pixel of them, worked out from how much it bends, and at most 128. A quarter of a circle needs more than that only if its radius is over about 25 times the drawing's side, and is still within a quarter of a pixel at the largest size the bounds allow.

**How close the drawings are.** Compared with the system's own smoothed fill, the shades at the edges differ a little. No pixel was off by more than 63 of 255 in about 8,900 random shapes of lines and curves within half the drawing's side of it, nor by more than 71 for the upper half of a circle of any radius up to 9,900, about the largest the bounds allow. In about 1,300 whose curves reach 30 times the drawing's side, which no logo needs, the worst was 115.

**Measured cost.** The costliest allowed file found is one path of 10,000 numbers in quadratic curves whose control points are far to the side, so that each is 128 lines, under 1,998 rectangles, each over the whole drawing. It takes about 0.16 seconds and 42 MB (an optimised build on the Mac Studio while it ran other work, 2026-12-27), and up to 0.31 seconds at background priority. It came from 25 hand-made hostile files and a search over 400 random mixes of shapes. Of about 40 files with 64,000 or so combining marks in one place each, the slowest takes 0.02 seconds. An ordinary logo takes about 1 millisecond. One file is read at a time, on the queue icons are decoded on, so a slow one holds up other pictures only.

**What is kept.** The 120 by 120 drawing, written as a PNG in the icons' folder, with 0106's file protection, backup exclusion, guard on late answers and removal at sign-out. No bytes of the file.

**What shows.** Beside a message that passed DMARC, from a sender not at a shared mailbox domain: a contact's photo, then the published logo of the sender's main domain, then the icon as 0131 has it, then initials. The logo fills the circle, on white. A recipient in compose has no message, so no verdict: their avatar shows the same pictures in the same order for the domain of their address, from what the phone already holds, and starts no lookup ([0136](0136-a-recipients-avatar-shows-the-icon-the-phone-holds.md)).

**Alternatives.** A package that draws SVG, or a web view, takes far more of the format than a logo needs, with costs and requests to guard against. Skipping unknown parts shows more logos, some of them wrong. Asking for the icon first and the logo later makes two requests for most companies.

## Limits

- **The certificate is never checked.** A record can name one (`a=`), which says that the company owns the logo. The app neither fetches nor reads it, so a logo is whatever the domain's DNS names. That is the trust a website's icon has. DNS answers aren't authenticated either.
- **"None" is kept until sign-out.** A company that publishes its first logo later keeps its icon or initials.
- **Some real logos are refused.** Among the nine, several use smooth curves (S) and one uses arcs (A). Those companies show their website's icon until PILLAR-294 widens the reader.
- **The list of top-level domains is as old as the app's copy.** A logo at a host under a newer one is refused.
- A public host name can lead to an address on the phone's own network. The request still needs a valid certificate for the name.

**Reopen if.** Companies' first logos are missed because "none" was kept, many real logos are refused, or something would treat the logo as proof of who sent a mail.
