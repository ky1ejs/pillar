# 0157. Verified mail in the inbox has its company's main domain looked up, before anything is opened

- **Date:** 2026-12-28
- **Source:** PILLAR-295 (goal: sender avatars), from Kyle's answer to PILLAR-D115, option A, "Published logos, before opening": "Pillar looks up the published logo, then the website icon, at the main domain of each verified sender in the inbox. Closest to Gmail. Senders' logo hosts see a request when mail arrives. Replaces the open-first rule from PILLAR-D96." Where the answer leaves a detail open, this is the loop's choice.
- **Supersedes,** for a company's main domain only, the rule of [0099](0099-domain-icons-wait-for-an-opened-mail-that-gmail-verified.md) that a domain is eligible only once its mail was opened, and "When" in [0106](0106-domain-icons-come-once-from-the-senders-own-domain.md). 0099's rules on verdicts stay, and so do 0106's limits on a request, the order of hosts in [0131](0131-a-companys-main-domain-is-asked-for-its-icon-first.md) and the logo's step in [0135](0135-a-companys-published-logo-comes-before-its-websites-icon.md).

**Context.** Gmail and Apple Mail show a company's logo in the inbox. Pillar showed initials until a mail from the company was opened, because 0099 let nothing go to a sender's site before that.

## What is asked

- **Who.** For each thread in the inbox, the sender its avatar stands for ([0098](0098-avatar-sender-is-read-with-the-row.md)), if Gmail found a DMARC pass for that message. Not the account's own mail, and not a domain at or below one on `SharedMailboxDomains.txt`.
- **What.** Only the company's main domain: its published logo, and if there is none its icon at 0106's two paths. For `k7f3.mail.shop.example` that is `shop.example`. No host below it is asked. A redirect is followed as [0109](0109-domain-icons-walk-up-to-the-companys-main-domain.md) says, so a main domain can send the request on to another host of its own.
- **Not a name that a service hands out.** Before an open, nothing is asked for mail from a domain under a suffix in the Public Suffix List's private section, such as `github.io` or a free subdomain service's. Each such name counts as a main domain (0109), and a sender can have one for each recipient without registering a domain, often for nothing. After an open it is asked as before. A country's two-part suffix, such as `co.uk`, is in the list's other section, so a company under one is asked at once.
- **Nobody, if the app can't tell.** Without the Public Suffix List or the list of shared mailboxes, nothing is asked. Nor is anything asked before the account's own addresses are stored, which a new sign-in's first sync fetches beside the mail: until then its own mail can't be told from others'.

## When

- **Three starts.** A sync that succeeds, a page of older verdicts that [0132](0132-inbox-mails-verdicts-are-read-in-the-background.md)'s backfill stores, and a verdict that opening a thread stores. The first listing of the account's own addresses starts it again, for the reason above. Each reads the inbox from the store and asks the companies that aren't settled.
- **What isn't one.** Showing, scrolling or searching the inbox or any other list. Mail outside the inbox is looked up only when it is opened.
- **Only while the app is in use.** A push can sync in the background. The companies it brings are asked once the app is in use. A lookup under way when the app stops being in use runs to its end, and no other starts.
- **Once.** A main domain that has answered isn't asked again until sign-out. One that gave no answer is asked again after a day at the earliest, at the next start, and at most three times in all. After that it waits for an open, which asks as it did before this record, and gives the inbox no more tries. Without that limit a host that never answers would get a request every day from one unopened mail. Offline, nothing is asked or noted.
- **How many.** The newest thread's company first, three at a time. An opened mail's walk doesn't wait for them: it has three places of its own, and while walks run, the inbox gets only what is left of three. No sync, backfill or open thread waits for a lookup.
- **The right to ask is checked as it is used.** The companies that wait are a list from the last reading of the inbox. When a company's turn comes, the store checks in the transaction that notes the lookup that the message which led to it still counts: its thread is in the inbox, its avatar stands for that message, the message passed, and the account didn't send it. It checks again before each request of the lookup, redirects included, so mail archived meanwhile ends it. Mail opened from the company lets it go on.
- **Sign-out** stops the lookups under way, drops those waiting, and lets none start until the account's mail is erased, however long that takes. If the erase fails, the account is signed out with its mail still stored, and lookups stay stopped. The next sign-in erases that mail first, and only then can lookups start.
- **What is stored.** A table of its own, `inboxLookup`, has when each main domain was last looked up for the inbox and how many times. The tables of 0109 and 0135 have only the last request to each host, by an open or not, so they can't count.

**After an open** nothing changes: the sender's domain is recorded as opened, and its walk runs as in 0131. If the main domain has answered by then, the walk takes that answer, and asks the hosts below it only if it had no icon. Reading a verdict is still not an open.

## What a company learns

- **The host asked,** which may be another company's for a logo (0135), learns that someone at the user's IP address asked for this company's picture, and when. That is a request from your IP address once its mail has arrived and the app is in use, not when you open the mail. For mail that comes overnight, it is when you next use Pillar. The request carries what 0106 lists and names no mail or address. The DNS resolver sees the name looked up.
- **Later mail** tells a host that has answered nothing. One that gives no answer, by a fault or on purpose, is asked on up to three days, so it can learn the IP address and a time the app was in use on each. After that only an open asks it.
- **A sender with a domain for each recipient.** PILLAR-D115 told Kyle: "A sender that uses a separate domain for each recipient could learn that your address works." Before this, it learned that only from an open. It still works, and also tells the sender a time that this person used Pillar after the mail arrived. It needs a registered domain for each recipient, paid for, with DMARC set up on each.
- **What keeps the cheaper form out.** A subdomain for each recipient costs a sender nothing. PILLAR-D115: "Asking only for the company's main domain, never the subdomain, stops the cheaper version of that, a subdomain for each recipient." So no subdomain is asked before an open, whatever the main domain answers. A name under a private suffix is as cheap, so it isn't asked either. The rule is only as good as the list: a service that hands out names and isn't in its private section looks like a company, and its one main domain is asked.

## What the first run after the update costs

An inbox can hold mail from hundreds of companies. These figures are worked out from the limits, not measured.

- **Requests.** One for a company with an icon at the first path, two for one with none, and at most eight with every redirect. 300 companies are 300 to 600 requests, and a DNS lookup for each.
- **Time.** Three at a time, at half a second a request, that is about one to two minutes. A site that never answers holds its place for 10 seconds, so 300 of those would take about 17 minutes. An inbox stored before verdicts were read is paced by 0132 as well: 150 messages a minute.
- **The app closes partway.** What was answered is kept. The three or fewer under way were noted as asked, so they wait a day and have used one of their three tries. The rest weren't noted, and the next launch's first sync asks them.

**Alternatives.** Asking as each row appears would tell a company when its mail was scrolled past, and put requests in a list's scrolling. A list of companies still to ask, kept in the store, would have to be kept in step with the inbox; reading the inbox again gives the same list. Counting the inbox's lookups and an open's walks together would make an opened mail wait behind sites that don't answer.

**Limits.**

- Many companies answer nothing useful at their main domain, only at a subdomain. Their rows show initials until an open, as before.
- A subdomain with no DNS entry, below a main domain that had answered with no icon before the open, isn't settled by the walk: it is looked up once a day, on days its mail is opened, as 0109's limits say. That was rare when the walk asked the main domain itself, and is usual now. No site sees it, only the DNS resolver.
- An alias added to the account since the last sync counts as someone else's address until the next listing.
- A company whose real domain is under a private suffix, such as a shop on its host's own domain, shows initials until its mail is opened.
- Mail archived, or followed by newer mail in its thread, during its company's lookup ends that lookup, which counts as a try. Other mail from the company can start the next a day later.
- Mail archived while its company waits isn't asked for. If the company has other mail in the inbox, the next start asks.

**Reopen if.** Kyle wants fewer requests or less told to senders, or senders are found to use a registered domain for each recipient.
