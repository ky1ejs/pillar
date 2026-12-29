# 0174. A company that gave no picture is looked up again 30 days later, and once with this update

- **Date:** 2026-12-29
- **Source:** PILLAR-393 (goal: sender avatars), from Kyle's answer to PILLAR-D162, option A, "Yes, about every 30 days": "The loop adds it as one small task. The update also asks once, right away, for every company now recorded as having no picture. A company without one hears from your phone about once a month while its mail is in your inbox." Its background told him: "the same requests as the first time, to the company's own main domain and its logo's host only, and only while its verified mail is in your inbox. Nothing below the main domain is asked. Companies whose picture Pillar has already aren't asked again." Where the answer leaves a detail open, this is the loop's choice.
- **Supersedes,** for a company's main domain that gave no picture, that its answer is kept until sign-out and asked for once:
  - in [0106](0106-domain-icons-come-once-from-the-senders-own-domain.md), "How often" and the limit that a site which had no icon "keeps none";
  - in [0131](0131-a-companys-main-domain-is-asked-for-its-icon-first.md), that a host that has answered isn't asked again;
  - in [0135](0135-a-companys-published-logo-comes-before-its-websites-icon.md), "Once" and the limit "'None' is kept until sign-out";
  - in [0155](0155-a-companys-logo-record-is-looked-up-at-its-main-domain-only-by-the-systems-resolver.md), "none, kept until sign-out" in its table and limits;
  - in [0157](0157-verified-mail-in-the-inbox-has-its-companys-main-domain-looked-up.md), "Once": no second request until sign-out, and three lookups "in all";
  - in [0161](0161-a-companys-home-page-is-read-for-its-icon-as-a-last-resort.md), "Once" for the page, and that a company whose page's icons failed waits for the next sign-in.
- **What stays.** Who is asked, in what order, with which limits on a request, three at a time and only while the app is in use. A picture is kept until sign-out and its company isn't asked again. So is every answer of a host below a main domain.

**Context.** Some shops' icons were missing though the app can find them. An earlier build had looked the shop up and kept "none", or had used its three lookups up: each lookup counted, also one that was answered, and each update that taught the app a new source used one. A company could reach three before the app could read home pages, and was then never asked again.

## A round

A main domain's lookups for mail in the inbox come in rounds.

- **A round begins** 30 days after anything was last asked of the main domain, by a lookup for the inbox or by an open. It asks for everything again: the logo's record, its file, both icon paths, the home page and the icon that names. As in any lookup, the first picture ends it.
- **Within a round,** a lookup a day at the earliest asks only for what hasn't been answered yet in it.
- **Three tries.** A round has at most three lookups in which the company's site doesn't answer. One in which it answers for the first time, at the paths or with its page, isn't counted. DNS answering for the logo doesn't make the site reachable, so such a lookup counts. So does one whose page comes but names only icons that fail, until 0161's third such day takes that as none. The paths and the page are two answers, so a round is at most five lookups, on five days. Most are one.
- **One that never answers** is asked on days 0, 1 and 2, then 32, 33 and 34, then 64, 65 and 66.
- **An open** starts no round, and goes by the kept answers, however old. Mail outside the inbox so never leads to a second request.

| What the phone knows of the main domain | Before this | Now, within 30 days of the last request | After 30 days |
|---|---|---|---|
| Never asked | A lookup | A lookup | – |
| A logo | Never asked again | The same | Never asked again |
| An icon, and no logo | Never asked again | The same | Never asked again |
| An icon, and the logo unknown | The logo, a day later, three lookups in all | The same, but the day the icon came isn't counted | Never asked again for the inbox |
| No logo, no icon at the paths, no icon on the page | Never asked again | The same | **A new round** |
| Something unanswered, fewer than three tries | What is unanswered, a day later | The same | **A new round** |
| Something unanswered, three tries used | Never asked again for the inbox | The same | **A new round** |
| Asked by opens only, all answered with none | Never asked again | The same | **A new round** |
| A host below the main domain, in any state | Asked only after an open, and once if it answers | The same | The same |

**One place decides.** `MailStore.dueInboxLookup` reads the main domain's rows in the four tables and says whether a lookup is due, and whether it is the first of a round. The list of companies to ask and the claim of each lookup both go by it.

## While a company is asked again

- **The earlier answer stands** until there is a new one. Three columns of `inboxLookup` (`logoIsOld`, `iconIsOld`, `pageIsOld`) say which of them the round has still to ask for, and the answers themselves stay in their tables. So nothing shown changes until there is a picture. If the network, DNS or the site fails, "none" is still what is kept, and that question is asked again the next day, within the three tries.
- **If the logo can't be looked up again,** the company still counts as having none, and the lookup goes on to the paths and the page.
- **A walk after an open** that comes to a main domain being asked at that moment waits for the request, as 0131 has it. If there is an icon now, it takes that. If the request fails, it goes on below with the earlier answer at once, where a main domain that never answered would hold it up for a day.
- **Below the main domain** nothing changes: a sender's walk that has ended stays ended, and the hosts keep their answers. An icon found below stays until the main domain has a logo, which comes first (0135).

## With this update

The migration gives each main domain without a picture a round at once: also one whose lookups were used up, or that was asked within the last day. No open or sign-out is needed. Companies with a picture and hosts below a main domain keep their rows as they are.

- **What it costs** is a first run's (0157): a full inbox can hold hundreds of companies, but only those without a picture are asked, newest mail first and three at a time.
- **The hosts it can't tell apart.** A main domain known only from an open made before the app looked for logos has no row that says it is one. It isn't given a round, but its logo and its page were never asked for, so the next lookup asks for those. If it gives no picture, its paths follow 30 days later.

## A body cut short

If an answer declares a length and fewer bytes come, it isn't an answer: not for an icon, a logo or a page. The app asks with `Accept-Encoding: identity` and refuses a compressed body, so the declared length is the body's. `URLSession` already fails a request over HTTP/1.1 whose connection closes early (seen on macOS 27 with a local server). The app now also counts the bytes, for a transport that ends such a body without an error. A page counts if its head had ended by then, since the app reads no further.

## What a company learns

A company without a picture sees the requests of 0157 and 0161 about once a month, while its verified mail is in the inbox and Pillar is in use, on up to five days in a row if its site answers only in part. Each tells it that someone at the user's IP address uses Pillar then, and so does the lookup of the logo's name to the DNS resolver. The request still names no mail or address, and says nothing of which mail was read. A sender that wants to be asked monthly needs only to give no picture. 0157 already told such a sender that the mail had arrived. Archiving its mail ends it.

**Alternatives.** Deleting the old answers when a round begins would need no columns, but a failing network would then turn "none" into "unknown", which holds up the walks below. A date for each answer would do the same as the three columns, with a rule in each table. Counting lookups in which anything was unanswered, as before, would use a try up on a day the site did answer.

**Limits.**

- A company that publishes its first picture shows initials for up to 30 days, and longer if its mail isn't in the inbox.
- A company with an icon that publishes its first logo later keeps the icon until sign-out.
- A picture that the site changes or removes stays as it was, as before.
- An open asks once a day for what is still unanswered, as before, and the 30 days count from that too. So a company whose mail is opened every few weeks or oftener, and whose logo can never be looked up, gets no new round.
- An app that is closed during a lookup may have used one of the three tries, as before.
- The days go by the phone's clock. One set back delays a round, and one set far ahead starts it early.

**Reopen if.** Companies' new pictures show too late, a site complains of the monthly requests, or icons should be refreshed too.
