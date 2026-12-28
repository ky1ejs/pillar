# 0155. A company's logo record is looked up at its main domain only, by the system's own resolver

- **Date:** 2026-12-28
- **Source:** PILLAR-293 (goal: sender avatars), from Kyle's answer to PILLAR-D115, option A, "Published logos, before opening". Its background told him: "Asking only for the company's main domain, never the subdomain, stops the cheaper version of that, a subdomain for each recipient."
- **Extends** [0135](0135-a-companys-published-logo-comes-before-its-websites-icon.md), and supersedes its "Not live yet": the live app now looks logos up. What starts a lookup is unchanged: opening verified mail ([0099](0099-domain-icons-wait-for-an-opened-mail-that-gmail-verified.md)).

**Context.** A company that publishes a logo for mail apps names its file in a DNS TXT record. 0135 built what follows the record. This is where the record comes from.

## The one name

The app looks up `default._bimi.` and the sender's main domain, and no other name. Mail from `k7f3.mail.shop.example` asks for `default._bimi.shop.example`.

- **Never the sender's subdomain.** Whoever runs a domain's DNS servers sees each name asked for below it. A subdomain for each recipient would tell them who opened which mail. The main domain is the same for every recipient. The source checks this itself, so a caller that hands it a subdomain gets an error and no lookup.
- **No other selector.** BIMI lets a mail name another record in a `BIMI-Selector` header. The sender writes that header, so it could name one for each recipient too. The app doesn't read it.
- **Nothing is asked** for a public suffix, a name that isn't a plain host name, a domain at or below a shared mailbox domain, or a main domain under a top-level domain that isn't on the bundled Public Suffix List or is `arpa` or `onion`, nor for anything if that list can't be read. So `printer.local` is never looked up.

**What is learned.** The network's DNS resolver, and the company's own DNS servers behind it, learn that someone asked for the main domain's logo record at that moment. For now that is when its verified mail is opened, and once lookups come before an open it will be when its mail arrives. The company's servers usually see the resolver's address, not the phone's. The app itself asks once and keeps the answer, and at most once a day while it has none.

## The API

`DNSServiceQueryRecord`, from the system's `dnssd` module, on iOS and macOS. It uses the DNS the phone is set up with, a VPN's or an encrypted one included.

- **Why no package or DNS service.** The system already does this. A package is more code to trust, and a DNS-over-HTTPS service would be a third party that learns each company (0106, "Why no icon service").
- **The reference is freed once.** The API calls back on a queue. `TXTQuery` is an actor that runs on that same queue, so an answer, the time limit and a cancellation can't run at the same time. The first of them frees the reference, on that queue as the API requires, and no call comes after that.
- **No Local Network prompt.** Apple's technote TN3179 says that resolving a name that isn't local with the system's resolver needs no local network access, also through `dnssd` and with a DNS server on the local network. A local name is one ending in `.local`, which is never asked for.

## Reading it

The bytes are whatever the domain publishes, and nothing authenticates them. So lengths are checked, bytes are compared rather than `String`s, and at most 4 KiB of a record and 64 records are read.

- A record's strings are joined. It counts if its first tag is `v=BIMI1`, in that case. Spaces and tabs around `;` and `=` are allowed.
- A record over 4 KiB, with a length that runs past its end, or that isn't UTF-8 doesn't count.
- `l=` is the logo's URL, which 0135's rules then judge. No `l=`, an empty one, two of them, two records that count, or more than 64 records are no logo.
- `a=`, the certificate, is never read.

## Answers and failures

| What the system says | Taken as |
|---|---|
| A record | the logo it names, or none |
| No such record, or no such name, and then a site answers in the same walk | none, kept until sign-out |
| The same, and no site answers | can't tell |
| The same, but the phone is offline by then | can't tell |
| Any other error, or nothing within 5 seconds | can't tell |

With "can't tell", nothing is kept, and the main domain is asked again after a day at the earliest. Offline, nothing is asked. The phone's connection is checked again after "no such record", since without a DNS server the system says exactly that (seen on macOS 27 on an interface with none).

A failing DNS server, and a network that counts as connected but has none, look like "no such record" too. So it is held to [0109](0109-domain-icons-walk-up-to-the-companys-main-domain.md)'s rule for hosts: kept only once the main domain, or a host below it, answers a request for an icon later in that walk.

At most three lookups run at once, since each is part of one of the three walks of 0106. Sign-out cancels them.

## Limits

- **A failure of the logo's name alone looks like "no record".** If DNS fails for `default._bimi.` while the company's site answers, nothing tells the two apart, and the company has no logo until sign-out.
- **A company whose icon was settled earlier** gets no request to its site, so "no such record" is never confirmed. It is looked up again on each day its mail is opened, which only DNS sees.
- **An alias can lead anywhere.** The system follows a `CNAME`, which companies use to have a service publish their record. One that leads to a `.local` name wasn't tried, so it isn't known whether it could bring up the Local Network prompt.
- DNS answers aren't authenticated, so a network can put a logo of its own in place of a company's. It shows only beside mail Gmail verified, and stays until sign-out.
- A company under a top-level domain newer than the app's list has no logo.

**Reopen if.** Companies' logos are missing because a failure was kept as "none", the prompt is seen, or companies turn out to publish their logo only under other selectors.
