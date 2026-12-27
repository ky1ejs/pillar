# Pillar

Pillar is the Gmail client I'm building for my iPhone, because every one I've tried gets something wrong. The app talks straight to Gmail. A small Go service in my homelab decides which mail may interrupt me and brings snoozed mail back.

It has one user, me, and one Gmail account. It isn't on the App Store.

<table>
  <tr>
    <td width="25%"><picture><source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/inbox-swipe-dark.png"><img src="docs/screenshots/inbox-swipe-light.png" alt="Pillar's inbox, with one conversation dragged part way to the right to show the Archive action behind it."></picture></td>
    <td width="25%"><picture><source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/snoozed-dark.png"><img src="docs/screenshots/snoozed-light.png" alt="The Snoozed list: three conversations that have left the inbox, each with the time it comes back."></picture></td>
    <td width="25%"><picture><source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/reply-dark.png"><img src="docs/screenshots/reply-light.png" alt="A reply being written. The From address is the alias the mail was sent to."></picture></td>
    <td width="25%"><picture><source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/search-dark.png"><img src="docs/screenshots/search-light.png" alt="Search results with the All Mail switch on, including an archived conversation."></picture></td>
  </tr>
  <tr>
    <td>Swipe to archive or delete</td>
    <td>Snooze takes mail out of the inbox</td>
    <td>Replies come from the alias the mail was sent to</td>
    <td>One switch widens search to archived mail</td>
  </tr>
</table>

The mail in the screenshots is made up.

## What the others miss

I used the first four on my own mail and noted what went wrong, up to December 2026. I haven't used the last two, so those points come from their makers' pages. Links go to the maker's own words.

**Apple Mail** came closest.

- **Snoozed mail stays in the inbox.** Remind Me brings a message [back to the top](https://support.apple.com/guide/iphone/check-your-email-iph461684497/ios) later, but leaves it in the list until then.
- **Swipes don't trigger easily.** I often had to swipe twice.
- **A tap can open the wrong mail.** A different message opened, and stayed on screen until the network fetched the right one.
- **Bulk triage is slow to sync.** More than 250 mails handled on the Mac took about 30 minutes to reach the iPhone.
- **Aliases are typed in by hand.** It doesn't pick them up from Gmail.
- **Search misses mail.** It didn't find an archived booking that Gmail on the web had in its top three.

**Gmail** has snooze and aliases right.

- **No Focus filter that I can find.** A work Focus can't hold back personal mail. Google's Focus support lets you [choose contacts](https://workspaceupdates.googleblog.com/2022/04/google-chat-notifications-from-chat-gmail-ios-focus-mode.html), not accounts or labels.
- **"Important" is Gmail's guess.** The choice is a [notification level](https://support.google.com/mail/answer/1075549), such as high priority only, not my own rules.
- **One badge for every account.** Work and personal mail are counted together.

**Spark** has a [Focus filter](https://sparkmailapp.com/help/tips-tricks/spark-on-ios16) and handles aliases well.

- **Slow to open.** Mail didn't load in the background, so I waited for it each time.
- **Some mail never loaded.** If the first try hit a bad connection, the message didn't load later either.
- **It pushes its AI features**, which I don't want.

**Outlook** puts [ads in the inbox](https://support.microsoft.com/en-us/Outlook/ads-in-outlook-mobile) for free users. Mine had a credit card ad at the top of Focused.

**Shortwave** (not used) [processes your mail in its own cloud](https://www.shortwave.com/security/). Its notifications filter [by label or sender](https://www.shortwave.com/docs/guides/customize-your-shortwave-settings/), and I found no Focus filter.

**Mimestream** (not used) keeps snooze [inside Mimestream](https://mimestream.com/help/user-guide/snoozing), because Gmail's API has none, so other mail apps [don't see it](https://mimestream.com/releases). Its iPhone app is [still a beta](https://mimestream.com/ios-beta) that needs a paid plan.

## What Pillar does instead

| What I want | How Pillar does it | Today |
|---|---|---|
| Only important mail interrupts me | [My rules](docs/service.md#notification-rules) decide: people I name, replies in threads I wrote in, people I've written to, sign-in codes and bookings. Everything else is silent. The push carries a message id and no mail. | The service's half is built. The app doesn't show alerts yet, and its Focus filter and badge aren't built. |
| Snoozed mail leaves the inbox | The mail leaves the inbox in Gmail itself, so it's gone in every client. The service puts it back on time. | Built |
| Swipes work first time | A swipe counts from 30% of the row's width, or 26% when it's quick. A tap opens the row you touched, even if a sync moves the list. | Built |
| Aliases just work | The From list is Gmail's own list of verified addresses. A reply goes from the address the mail was sent to. | Built |
| Fast, and fine offline | The app reads from a database on the phone. Archive, delete, label, snooze and send all work offline and queue until there's a connection. | Built |
| Bulk triage syncs at once | One Gmail request changes up to 1,000 messages. | Built |
| Search finds the mail | The inbox by default. All Mail also asks Gmail's own search. | Built |

It also blocks likely tracking pixels while loading a mail's other images. A Mac app is [on the way](docs/decisions/0125-a-native-mac-app-joins-pillar-on-shared-modules.md).

## Find your way around

- [`FOUNDING.md`](FOUNDING.md): the design, the requirements and the trade-offs.
- [`docs/decisions/`](docs/decisions/README.md): every settled choice, with its reason.
- [`docs/service.md`](docs/service.md): the mail service.
- [`AGENTS.md`](AGENTS.md): how to build, test and change it. AI agents write most of the code.
