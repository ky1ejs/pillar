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
- **Also supersedes,** for mail in the inbox, that a company with an icon has its logo asked for again when that lookup failed (0135, 0155 and 0157: a day later, within the three lookups).
- **What stays.** Who is asked, in what order, with which limits on a request, three at a time and only while the app is in use. A picture is kept until sign-out and its company isn't asked again. So is every answer of a host below a main domain.

**Context.** Some shops' icons were missing though the app can find them. An earlier build had looked the shop up and kept "none", or had used its three lookups up: each lookup counted, also one that was answered, and each update that taught the app a new source used one. A company could reach three before the app could read home pages, and was then never asked again.

## A round

A main domain's lookups for mail in the inbox come in rounds, until there is a picture.

- **The first round** is 0157's: up to three lookups, on three days, each a day after the last at the earliest. The first asks for everything. The others ask only for what has no answer yet. Most companies answer at once, so theirs is one lookup.
- **Each later round is one lookup, on one day,** 30 days after the last one. It asks for everything again: the logo's record, its file, both icon paths, the home page and the icon that names. As in any lookup, the first picture ends it. Whatever fails in it waits for the next round.
- **So a company without a picture is asked on one day in 30,** 12 or 13 a year, once its first round is over. One that never answers is asked on days 0, 1 and 2, then 32, 62 and 92. Opens come on top.
- **A picture ends it.** A company with a logo or an icon isn't asked again for the inbox, also where the logo's lookup failed on the day the icon came. Only an open asks for that logo then, at most once a day until there is an answer, also where "none" was kept before. The one exception is a first question, not a second: an icon kept by a version that didn't look for logos yet still has its logo asked for once.
- **Offline is no lookup.** The round waits for a connection.
- **An open is apart.** It asks what it did before, starts no round, and neither uses one up nor puts one off. It goes by the kept answers, however old, but for a logo whose newest lookup got no answer: it asks for that again.

| What the phone knows of the main domain | Before this | Now, for mail in the inbox |
|---|---|---|
| Never asked | A lookup | The first round |
| A logo or an icon | Never asked again, but for a logo not known yet | Never asked again |
| No picture, all answered | Never asked again | **One lookup, 30 days after the last** |
| No picture, something unanswered, fewer than three lookups so far | What is unanswered, a day later | The same |
| No picture, something unanswered, the first round over | Never asked again for the inbox | **One lookup, 30 days after the last** |
| Asked by opens only, all answered with none | Never asked again | **The first round, 30 days after the open** |
| A host below the main domain, in any state | Asked only after an open, and once if it answers | The same |

**One place decides.** `MailStore.dueInboxLookup` says whether a lookup is due and how old a "none" must be for it to ask again. The list of companies to ask and the claim of each lookup both go by it. The time and the number of the lookups for the inbox are in `inboxLookup`, which has the columns it had, and which no open writes. `companyLogo.askedAgainAt` has when a logo kept as "none" was last asked for without an answer, by either. So one question that never gets an answer, asked again at each open, holds nothing else up.

**What the three count.** As in 0157, all of the first round's lookups count towards the three, also one that the site answered in part. That can no longer cost a company more than the rest of its first round, since the next round comes whatever the count is.

## While a company is asked again

- **The earlier answer stands** until there is a new one. Its row, with its date, changes only when an answer comes. So nothing shown changes until there is a picture, and if the network, DNS or the site fails, "none" is still what is kept.
- **If the logo can't be looked up again,** the company still counts as having none, and the lookup goes on to the paths and the page.
- **A walk after an open** that comes to a main domain being asked at that moment waits for the request, as 0131 has it. If there is an icon now, it takes that. If the request fails, it goes on below with the earlier answer at once, where a main domain that never answered would hold it up for a day.
- **Below the main domain** nothing changes: a sender's walk that has ended stays ended, and the hosts keep their answers. An icon found below stays until the main domain has a logo, which comes first (0135).

## With this update

The migration gives each main domain without a picture a first round at once: also one whose lookups were used up, or that was asked within the last day. It removes the note of their lookups and dates their answers back, so all is asked again. If something fails, the round has its other two days. No open or sign-out is needed. Companies with a picture and hosts below a main domain keep their rows as they are.

- **What it costs** is a first run's (0157): a full inbox can hold hundreds of companies, but only those without a picture are asked, newest mail first and three at a time.
- **The hosts it can't tell apart.** A main domain known only from an open made before the app looked for logos has no row that says it is one. The migration leaves it alone, but its logo and its page were never asked for, so the next lookup asks for those. If it gives no picture, its paths follow with the next round, 30 days later.

## A body cut short

If an answer declares a length and fewer bytes come, it isn't an answer: not for an icon, a logo or a page. The app asks with `Accept-Encoding: identity` and refuses a compressed body, so the declared length is the body's. `URLSession` already fails a request over HTTP/1.1 whose connection closes early (seen on macOS 27 with a local server). The app now also counts the bytes, for a transport that ends such a body without an error. A page counts if its head had ended by then, since the app reads no further.

## What a company learns

A company without a picture sees the requests of 0157 and 0161 on one day in 30, while its verified mail is in the inbox and Pillar is in use. Each tells it that someone at the user's IP address uses Pillar then, and so does the lookup of the logo's name to the DNS resolver. The request still names no mail or address, and says nothing of which mail was read. A sender that wants to be asked monthly needs only to give no picture. 0157 already told such a sender that the mail had arrived. Archiving its mail ends it.

**Alternatives.** Deleting the old answers when a round begins would let a failing network turn "none" into "unknown", which holds up the walks below. Counting the 30 days from the last request of any kind, an open's too, would leave a company whose mail is opened every few weeks without another round, if one question never gets an answer. Three days in each round would find a picture sooner where a day's lookup fails, and ask a company with one lasting fault on 36 days a year or more. Kyle's answer says about once a month.

**Limits.**

- A company that publishes its first picture shows initials for up to 30 days, and longer if its mail isn't in the inbox.
- A later round that fails, because the site is down that day or the app is left or loses its connection during the lookup, is over. The next is 30 days later.
- **A company can keep its website icon though it publishes a logo,** if the logo couldn't be looked up on the day the icon came. The icon stays until one of the company's mails is opened, a day or more later, when the logo can be reached. If none is, it stays until sign-out.
- A company with an icon that publishes its first logo later keeps the icon until sign-out.
- A picture that the site changes or removes stays as it was, as before.
- An open asks once a day for what is still unanswered, as before, so a company with a lasting fault also hears from the phone on days its mail is opened. What an open asked for within the last day, a round leaves out.
- The days go by the phone's clock. One set back delays a round. One set ahead can start a round early, and once it is put right the next comes 30 days after the wrong date.

**Reopen if.** Companies' new pictures show too late, a site complains of the monthly requests, or icons should be refreshed too.
