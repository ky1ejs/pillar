# 0106. A company's icon is asked for once, from its own domain, after its verified mail is opened

- **Date:** 2026-12-26
- **Source:** PILLAR-242 (goal: sender avatars), the second part of the safeguards in PILLAR-D96, which Kyle answered with A. Builds on [0099](0099-domain-icons-wait-for-an-opened-mail-that-gmail-verified.md), which says when a domain is eligible, [0098](0098-avatar-sender-is-read-with-the-row.md) for the avatar, and [0069](0069-tracking-pixels-are-decided-from-webkits-dom-and-images-load-through-the-app.md) and [0072](0072-remote-images-are-cached-on-disk.md) for how the app fetches and keeps a mail's images.

**Context.** A company's mail shows its site's icon in the avatar. That needs a request to somewhere, and whoever answers it learns something. PILLAR-D96 chose the sender's own domain. Where the task left a detail open, this record takes the reading that makes fewer requests.

**What is asked, and when.**

- **When.** Opening a thread with a message whose From domain 0099 records: a DMARC pass from Gmail, not a shared mailbox, not the account's own. `ThreadModel.recordOpenedDomains` is the only caller. The inbox, search, sync, notifications and launch ask nothing.
- **What.** `https://<domain>/apple-touch-icon.png`, then `https://<domain>/favicon.ico` if the first gives no usable image. `<domain>` is the From domain exactly. No page is fetched or read.
- **Never asked.** A host on `TrackerHosts.txt` or under one, and anything that isn't a plain public host name, such as an IP address, a name with a port, or a domain written in its own script.
- **Redirects.** Followed at most 3 times, only over https on the usual port, only to the same domain or its `www.` host.
- **Limits.** 10 seconds a request, 1 MiB read. Only a 200 answer counts, and only a PNG, ICO, JPEG, GIF or WebP that decodes as a whole image with a shorter side of at least 32 pixels and a longer one of at most 1024. The largest of the first 32 images in an `.ico` file is taken, and only the first image of any other type.
- **What it may cost.** A small file can unpack to a huge image: 146 KB of interlaced PNG, 4096 pixels wide, took 130 MB to decode, and a 1 MB TIFF of 9,000 images took 25 seconds. So the types and sizes above are limited, at most three domains are asked at once, and one icon is decoded at a time, on a queue of its own. Of the files tried, none now takes more than 10 MB or 0.04 seconds, and 20 at once take no more memory than one (measured in a simulator on a Mac).

**How often.** Once. What a domain answered, an icon or none, is kept in `openedDomain` until sign-out, and it is never asked again. A redirect elsewhere, a request for a password and any status but 200 or 5xx are answers: no icon. No connection, a timeout, an unknown host, a failed TLS handshake, a bad certificate and a 5xx are not, and end the attempt without trying the second path. A hotel's sign-in page can cause the handshake and certificate errors, so they don't show what the site itself would say. The next open of that domain's mail then tries again, at most once a day. The time of an attempt is written before its first request, so two opens at once, or the app ending midway, don't ask twice. While the phone is offline no attempt is made or noted, so the next open with a connection asks at once.

**What the site learns.** That someone at the user's IP address asked for its icon at that moment, and so probably opened something from the domain. Not which mail, nor which address. The domain is asked once, so later opens tell it nothing. It also gets what every such request carries: a language list, which `URLSession` adds from the phone's settings, and the TLS handshake. The DNS resolver sees the name looked up.

**What is never sent.** No cookie, credential, `Referer` or address, and no name of the app. The request says `User-Agent: Mozilla/5.0`, as 0069's does. PILLAR-242 asked for the system's default user agent, and this departs from it: `URLSession`'s default names the app and its build, which would tell the site that the reader uses Pillar.

**Where icons live.** `Application Support/Pillar/DomainIcons`, one file per domain, scaled to at most 120 pixels a side and written again as a PNG, so no bytes from a site are kept. It uses `RemoteImageCache` with a folder of its own and no size limit, since an evicted icon would never be asked for again. So the file protection, the backup exclusion and the guard on late answers are 0072's. Sign-out removes the folder, and the results go with the store. An answer that comes later writes neither.

**What shows.** An avatar shows the icon only beside a message that passed DMARC. For a row, that is the message its avatar sender comes from; in a thread, each message goes by its own verdict. Any other message from the domain shows initials. The domain is read from the same stored address the verdict was judged on. The row's query passes that address in hex, so nothing a sender puts in it can cut it short. The first open of a company's mail shows initials until the site answers, then the icon, with the thread still open. The circle is white in both appearances, since sites draw icons for light pages, and the same size as the initials', so no row changes height. Icons are read off the main thread, and nothing waits for one: a thread opens with initials, or with the icon if it is already in memory.

**Why no icon service.** Google, DuckDuckGo and others serve icons for any domain. One company would then learn each company the user opens mail from, tied to the user's IP address. The sender's own site learns only about itself, and less than the images in its mail already tell it (0063).

**Reuse.** The requests go through 0069's transport, with its limits made parameters and redirects handed back for the stricter rule here. 0069's `RemoteImageFetcher` itself isn't used: it takes any https redirect, needs an `image/` type, which a `favicon.ico` may lack, and streams to a web view.

**Alternatives.** Reading the site's home page for its declared icons finds more of them, and fetches and parses a page. Refreshing icons would tell the site about later opens. BIMI, which publishes a logo in DNS, covers few senders and is still a request.

**Limits.** A domain with no icon of its own shows initials; mail from a subdomain is PILLAR-243. A site that changes its icon keeps the old one here until sign-out, and one that had none keeps none. Icons aren't backed up but the store may be, so a restored phone can hold a result with no file, and shows initials. A site that is broken for good, say with no server at the domain or an expired certificate, is tried once a day, and only on days its mail is opened. No test asks a real site.

**Reopen if.** Many companies' icons turn out to be missing, an icon needs refreshing, or something else in the app would start a request.
