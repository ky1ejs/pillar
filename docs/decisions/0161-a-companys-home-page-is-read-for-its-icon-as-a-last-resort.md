# 0161. A company's home page is read for the icon it names, as a last resort, and an icon may be a JPEG

- **Date:** 2026-12-28
- **Source:** PILLAR-366 (goal: sender avatars), from Kyle's answer to PILLAR-D143, option A, "Yes, as a last resort": "A new task reads the home page's icon line when nothing else is found, and accepts JPEG icons. Companies already marked as having no icon are asked once more. It starts after the avatar code has moved into its module (PILLAR-265), as PILLAR-D118 says." Where the answer leaves a detail open, this is the loop's choice.
- **Supersedes,** in [0106](0106-domain-icons-come-once-from-the-senders-own-domain.md): "No page is fetched or read", "Only PNG and ICO", and its alternative about reading the home page. For a main domain with no icon it adds a step to the walk of [0131](0131-a-companys-main-domain-is-asked-for-its-icon-first.md) and to the lookup of [0157](0157-verified-mail-in-the-inbox-has-its-companys-main-domain-looked-up.md), whose rules on who is asked, when and how often stay. So do 0106's limits on a request and [0109](0109-domain-icons-walk-up-to-the-companys-main-domain.md)'s on redirects, and all of [0155](0155-a-companys-logo-record-is-looked-up-at-its-main-domain-only-by-the-systems-resolver.md) on the logo's record.

**Context.** Some companies whose picture Gmail shows had initials in Pillar. Two shops' sites were looked at. Neither publishes a logo or has a file at either usual path. Each names its icon in its home page, about 25,000 bytes into a page of about 870,000. One is a PNG. The other is a JPEG whose link says it is a PNG.

## When a page is asked for

- **After everything else.** The main domain gave no logo, and it answered at both paths with nothing the app can use. Then `https://<main domain>/` is asked for, and the icon it names.
- **Only the main domain's.** If the page gives no icon, the hosts below are walked after an open as 0131 has it. Their pages are never asked for.
- **Once.** The answer, an icon or none, is kept until sign-out in a table of its own, `homePage`. An icon is then the main domain's, as one from a path is: kept, shown, hidden in a bug report and removed in the same ways.
- **A failure keeps nothing.** The page is asked for again a day later at the earliest, and before an open only within 0157's three lookups. Meanwhile nothing below the main domain is asked, as when the main domain itself can't be reached (0131).
- **An icon that fails, on a page that came,** has the three days that an unknown logo has (below). An icon fails by an error of the server, or by no answer. The second icon the page names is still tried, in the same lookup. If neither gives a picture, nothing is kept and the page is asked for again a day later. On the third such day, the page is kept as naming no icon: it isn't asked for again, and after an open the hosts below are asked that same day. The days needn't follow each other, and a day the page didn't come doesn't count. A column of `homePage`, `daysWithoutIcon`, has the count. Without this end, one broken address would have the page asked for each day and hide an icon at a host below, for good.
- **What the logo's lookup gave** decides whether the page may be asked for. Kyle was told that the page is only for a company with no published logo. The two paths don't wait for it ([0135](0135-a-companys-published-logo-comes-before-its-websites-icon.md)).

| The logo | The page |
|---|---|
| Found and drawn | never asked for, and nor are the paths |
| DNS has no record, or one that names no logo | asked for in the same lookup, also before 0155 keeps that answer |
| The record names a file that the app can't take | asked for in the same lookup, since the company has no logo the app can show |
| Can't tell: DNS or the logo's file gave an error or no answer | waits, and so do the hosts below, but on the third such day it is asked for |

- **Why it waits only so long.** A network or a DNS server can fail for the logo's name every time while the company's site works. Waiting for an answer would then hide the icon, and any at a host below, for good. The days needn't follow each other, and the third can be the last of 0157's three lookups. The logo stays unknown and is asked for as before, so it shows once it can be fetched. A column of `companyLogo`, `daysWithoutAnswer`, has the count. A lookup that ends because its mail was archived, or offline, doesn't count.
- **The page's answer counts as the site's** for 0155. Where the paths were asked for on an earlier day, only the page can show that the network works, and then "no such record" is kept as no logo.
- **Companies kept as having no icon** from before this are asked for their page once, not for their paths. That happens at the next lookup for the inbox or the next open, also where the sender's own walk had ended. A company that had used its three lookups for the inbox gets one back. If its logo can't be looked up then, its page waits for opens on two more days.
- **A main domain that DNS doesn't find** has no page. One kept as having no icon from before may be such a domain. Its page is then looked up once a day, on days its mail is opened, until a host below it answers. The hosts below are asked meanwhile.

## What is read

- **The request** is 0106's, with `Accept: text/html`: https, no cookie, `Referer` or name of the app, 10 seconds, and at most three redirects within the company. Only a 200 answer of type `text/html` counts.
- **The start of the page:** up to `</head>` or `<body`, and at most 256 KiB, ten times what the two pages need. Then the connection is ended. A little more can have arrived by then, up to the transport's 1 MiB.
- **Only `link` elements** whose `rel` has the word `icon` or `apple-touch-icon`. Comments, and the content of scripts, styles, titles and templates, are stepped over as a browser does. The app runs nothing, and loads nothing but the icon. A `<base>` is ignored.
- **At most two icons.** Those with the most pixels an avatar can use come first, by the page's `sizes`. Without that, an `apple-touch-icon` counts as 180 pixels a side and an `icon` as 32. An SVG is left out, since the icon check takes none, and so are the two paths already asked for and the page itself.
- **Each request once.** Addresses are compared, and sent, in one form: the scheme and host in lower case, with no port, fragment, `.` or `..`. The path and query stay as the page wrote them.
- **Only at the company:** https on the usual port, at a host with the same main domain that isn't a tracker's, with no name or password in the address. A `data:` address is refused. So is a host of more than the 253 bytes DNS allows, before its main domain is looked for: the Public Suffix List's check, which every host goes through, refuses it. One written in more than 800 bytes, with any name, password and port, is refused before the address is parsed. 253 bytes fit in that also with each escaped. A redirect's address may have 8 KiB at most.
- **The address is used as the page gives it.** The two shops' addresses set the size, 32 pixels, in `width` and `height`. A larger one would look sharper, but a rewritten address is one the site never gave out, and may answer nothing.

## JPEG

The file check takes a JPEG by its bytes, whatever type the site or the page declares, from any of the places an icon comes from. 0106's limits hold: 1 MiB, and sides of 32 to 1024 pixels.

- **What the system's reader sees** is a file that `DomainIconFile` writes again: the frame's header, the tables and the pixels, each checked, with a header of the app's own. Exif with its thumbnail, colour profiles, comments and any other part never reach it. The compressed pixels do, as they came.
- **Taken:** baseline and progressive, 8 bits, in grey or in brightness and two tints. Each colour must have been drawn, and the file must have its end.
- **Refused:** more than 32 passes over the image, four inks, colours stored as red, green and blue, and every other kind of frame. The usual encoders make about ten passes. Without a limit, 1 MiB could hold 60,000, each over the whole image.
- **What that loses.** An icon turned by its Exif data shows unturned. Without its profile, a wide-gamut icon looks slightly different, as a PNG does. Unlike a PNG's, a JPEG's pixels aren't unpacked by the app first, so one damaged inside can show partly grey.

## What the site learns

One more request to a site that has usually just answered two: that someone at the user's IP address asked for its home page, then its icon. It names no mail or address. The page can put the icon at any host of the company's, or in an address made for this request, but it learns no more from that than from the page's request. A site's visitor count may include the request. No other company is asked.

With every redirect, a lookup before an open makes at most 20 requests to the main domain, where 0157 had eight, and a walk after one at most 52, where 0109 had 40. The logo adds one DNS lookup and at most four requests to the host of its file (0135, 0155). After the update, each company with no icon costs one request for its page, and usually one for the icon.

## Measured cost

An optimised build on the Mac Studio, 2026-12-28. The tests repeat the costliest files in an unoptimised build and attach their times.

- **A page, from its bytes to the addresses to ask for,** takes about 0.03 seconds at most, of some 180 hostile ones. The slowest names 64 icons, the most that are kept, each at a host of 253 bytes with some 120 labels, and none that may be asked for: 0.027 to 0.033 seconds from run to run, nearly all of it finding each host's main domain. That takes time by the square of the labels, which is why a host's length has a limit. Without one, a page of 130 KB took 1.6 seconds, and one that a redirect had put at a host of 16,000 bytes took 105. A host in another script is turned into ASCII as the address is parsed, by the square of its label: 0.026 seconds at 800 bytes, and 0.083 at 2,000 without that limit. This is for a page that comes in pieces as a network sends them. In 262,144 pieces of a byte each, any page costs 0.11 seconds, spread over as many arrivals.
- **The reader alone** takes one step for each byte, and compares bytes, never `String`. Of 24 kinds of page at the limit, the slowest takes 0.006 seconds: links with 510 sizes each. Text takes 0.0006. It keeps 2,048 bytes of a value.
- **Reading a JPEG** takes at most 0.008 seconds and 5.2 MB, in 18 files. The costliest are noise of the largest size, at about 1 MiB. 32 thin passes take 0.004 seconds, and 330,000 restarts 0.005. The PNGs of 0106 cost more.

**Alternatives.** An HTML parser, or a web view, would read a page as a browser does, with far more code facing an untrusted page. A site's web manifest names icons too, at the cost of another request. Asking for the page first would spare many companies the two paths, and fetch a page from every one of them.

**Limits.**

- An icon named after the first 256 KiB, added by a script, or at a host of another domain isn't found.
- A site that compresses its page though asked not to gives none, since the transport refuses it (0069).
- A company whose page never answers this app holds up the hosts below its main domain.
- A company whose page names only icons that fail shows initials until the third such day, and an icon that works again after that isn't seen until the next sign-in. Before an open, the three days are all of 0157's lookups.
- A company whose logo can't be looked up shows initials for two days more. After three such days its page may be asked for though it does publish a logo.
- A page in UTF-16 names nothing the app can read.

**Reopen if.** Companies' icons are missed because they are at a shop system's own domain, the 32-pixel icons look too coarse, or pages that never answer hide icons at subdomains.
