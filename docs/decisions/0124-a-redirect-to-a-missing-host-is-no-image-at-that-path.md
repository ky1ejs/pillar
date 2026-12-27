# 0124. A redirect to a host DNS doesn't find is no image at that path

- **Date:** 2026-12-26
- **Source:** PILLAR-257 (goal: sender avatars), from the review of [0109](0109-domain-icons-walk-up-to-the-companys-main-domain.md)'s change: https://github.com/ky1ejs/pillar/pull/194#discussion_r5062806512. Corrects [0106](0106-domain-icons-come-once-from-the-senders-own-domain.md)'s rule that an unknown host always ends the attempt, and adds to 0109 and [0099](0099-domain-icons-wait-for-an-opened-mail-that-gmail-verified.md). The rest of all three stays.

**Context.** Since 0109 a redirect may lead to any host of the company. When DNS didn't find that host, the app took it for a failure of the network: it never tried `/favicon.ico`, and asked the site again each day its mail was opened.

**Choice.**

- **A redirect to a missing host.** That path has no image. The second path is tried, and the host first asked is settled by what the two paths gave.
- **A host that has answered can't be missing.** If DNS fails for a host that already answered while the same path was asked, or for the host first asked once its first path has answered, the network failed. As before, the attempt ends and nothing is kept.
- **The host first asked.** A DNS failure on its first request counts as 0109 says: missing only if a host above it answers in the same walk.
- **A domain listed after it was recorded.** `SharedMailboxDomains.txt` grows. A domain recorded as a company's before it was listed shows no icon and starts no request once it is on the list, or below a domain that is. At launch, before the first frame, the app deletes such domains from `openedDomain`, and opening mail already checks the list. The icon file, and `iconHost`'s answer for the host, stay until sign-out, and nothing shows them.

**Reason.** The host that sent the redirect has just answered, so the network works. 0109 already accepts that proof for a missing host lower in a walk.

**Alternative.** Refusing redirects to other hosts of the company would lose the icons that 0109 allowed them for.

**Limits.** If DNS fails for the redirect's host though it exists, on either path, and no path gives an icon, the host first asked is recorded as having no icon until sign-out. The second path's request doesn't catch this: it goes to the host that has just answered, usually over the connection already open, so it looks nothing up. A phone that loses its connection altogether after the first path's redirect is still caught, since the second path's request then fails too.

**Reopen if.** Icons are found missing for sites that have one behind such a redirect.
