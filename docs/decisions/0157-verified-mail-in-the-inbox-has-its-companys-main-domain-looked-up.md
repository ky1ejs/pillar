# 0157. Verified mail in the inbox has its company's main domain looked up, before anything is opened

- **Date:** 2026-12-28
- **Source:** PILLAR-295 (goal: sender avatars), from Kyle's answer to PILLAR-D115, option A, "Published logos, before opening": "Pillar looks up the published logo, then the website icon, at the main domain of each verified sender in the inbox. Closest to Gmail. Senders' logo hosts see a request when mail arrives. Replaces the open-first rule from PILLAR-D96." Where the answer leaves a detail open, this is the loop's choice.
- **Supersedes,** for a company's main domain only, the rule of [0099](0099-domain-icons-wait-for-an-opened-mail-that-gmail-verified.md) that a domain is eligible only once its mail was opened, and "When" in [0106](0106-domain-icons-come-once-from-the-senders-own-domain.md). 0099's rules on verdicts stay, and so do 0106's limits on a request, the order of hosts in [0131](0131-a-companys-main-domain-is-asked-for-its-icon-first.md) and the logo's step in [0135](0135-a-companys-published-logo-comes-before-its-websites-icon.md).

**Context.** Gmail and Apple Mail show a company's logo in the inbox. Pillar showed initials until a mail from the company was opened, because 0099 let nothing go to a sender's site before that.

## What is asked

- **Who.** For each thread in the inbox, the sender its avatar stands for ([0098](0098-avatar-sender-is-read-with-the-row.md)), if Gmail found a DMARC pass for that message. Not the account's own mail, and not a domain at or below one on `SharedMailboxDomains.txt`.
- **What.** Only the company's main domain: its published logo, and if there is none its icon at 0106's two paths. For `k7f3.mail.shop.example` that is `shop.example`. No host below it is asked. A redirect is followed as [0109](0109-domain-icons-walk-up-to-the-companys-main-domain.md) says, so a main domain can send the request on to another host of its own.
- **Nobody, if the app can't tell.** Without the Public Suffix List or the list of shared mailboxes, nothing is asked. Nor is anything asked before the account's own addresses are stored, which a new sign-in's first sync fetches beside the mail: until then its own mail can't be told from others'.

## When

- **Three starts.** A sync that succeeds, a page of older verdicts that [0132](0132-inbox-mails-verdicts-are-read-in-the-background.md)'s backfill stores, and a verdict that opening a thread stores. The first listing of the account's own addresses starts it again, for the reason above. Each reads the inbox from the store and asks the companies that aren't settled.
- **What isn't one.** Showing, scrolling or searching the inbox or any other list. Mail outside the inbox is looked up only when it is opened.
- **Only while the app is in use.** A push can sync in the background. The companies it brings are asked once the app is in use. A lookup under way when the app stops being in use ends, and no other starts.
- **Once.** A main domain that has answered isn't asked again until sign-out. One that gave no answer is asked again after a day at the earliest, at the next start. Offline, nothing is asked or noted.
- **How many.** The newest thread's company first, three at a time. An opened mail's walk doesn't wait for them: it has three places of its own, and while walks run, the inbox gets only what is left of three. No sync, backfill or open thread waits for a lookup.
- **Sign-out** stops the lookups under way and drops those waiting. The store lets a request be claimed only while it holds the verified mail that led to it, still in the inbox, so nothing is noted after sign-out.

**After an open** nothing changes: the sender's domain is recorded as opened, and its walk runs as in 0131. If the main domain has answered by then, the walk takes that answer, and asks the hosts below it only if it had no icon. Reading a verdict is still not an open.

## What a company learns

- **The host asked,** which may be another company's for a logo (0135), learns that someone at the user's IP address asked for this company's picture, and when: a request from your IP address when its mail arrives, not when you open it. The request carries what 0106 lists and names no mail or address. After it has answered, later mail tells it nothing. The DNS resolver sees the name looked up.
- **A sender with a domain for each recipient.** PILLAR-D115 told Kyle: "A sender that uses a separate domain for each recipient could learn that your address works." Before this, it learned that only from an open. It needs a registered domain for each address, with DMARC set up on each.
- **What keeps the cheaper form out.** A subdomain for each recipient costs a sender nothing. PILLAR-D115: "Asking only for the company's main domain, never the subdomain, stops the cheaper version of that, a subdomain for each recipient." So no subdomain is asked before an open, whatever the main domain answers.

## What the first run after the update costs

An inbox can hold mail from hundreds of companies. These figures are worked out from the limits, not measured.

- **Requests.** One for a company with an icon at the first path, two for one with none, and at most eight with every redirect. 300 companies are 300 to 600 requests, and a DNS lookup for each.
- **Time.** Three at a time, at half a second a request, that is about one to two minutes. A site that never answers holds its place for 10 seconds, so 300 of those would take about 17 minutes. An inbox stored before verdicts were read is paced by 0132 as well: 150 messages a minute.
- **The app closes partway.** What was answered is kept. The three or fewer under way were noted as asked, so they wait a day. The rest weren't noted, and the next launch's first sync asks them.

**Alternatives.** Asking as each row appears would tell a company when its mail was scrolled past, and put requests in a list's scrolling. A list of companies still to ask, kept in the store, would have to be kept in step with the inbox; reading the inbox again gives the same list. Counting the inbox's lookups and an open's walks together would make an opened mail wait behind sites that don't answer.

**Limits.**

- Many companies answer nothing useful at their main domain, only at a subdomain. Their rows show initials until an open, as before.
- A subdomain with no DNS entry, below a main domain that had answered with no icon before the open, isn't settled by the walk: it is looked up once a day, on days its mail is opened, as 0109's limits say. That was rare when the walk asked the main domain itself, and is usual now. No site sees it, only the DNS resolver.
- An alias added to the account since the last sync counts as someone else's address until the next listing.
- Mail archived while its company waits isn't asked for. If the company has other mail in the inbox, the next start asks.

**Reopen if.** Kyle wants fewer requests or less told to senders, or senders are found to use a registered domain for each recipient.
