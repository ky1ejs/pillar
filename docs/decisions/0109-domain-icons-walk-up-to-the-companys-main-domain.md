# 0109. A domain icon is looked for at the sender's domain, then at each parent up to the company's main domain

- **Date:** 2026-12-26
- **Source:** PILLAR-243 (goal: sender avatars) and Kyle's answer on PILLAR-D103: "Just walk up the subdomains until you find an image". What the answer doesn't state is the loop's choice. Extends [0106](0106-domain-icons-come-once-from-the-senders-own-domain.md), and supersedes its "exactly" for the domain asked and its rule for redirects. What starts a request, what a request carries, which images are taken and when an icon shows stay as 0106 has them.

**Context.** Companies often send from a subdomain, such as `news.shop.example`, whose own host has no icon and often no website or DNS entry. 0106 asked that host alone, so such mail showed initials.

**The walk.** For mail from `k7f3.mail.shop.example`, the app asks `k7f3.mail.shop.example`, then `mail.shop.example`, then `shop.example`, each at 0106's two paths. It stops at the first icon, or after the main domain. The main domain is the public suffix and one label more: `shop.example`, `example.co.uk`, `someone.github.io`. Nothing above it is asked, since unrelated owners share it. Mail from a public suffix itself asks nothing.

- **Why it starts at the full domain.** That finds the most specific icon, such as a product's own. PILLAR-D103 offered asking only the main domain, which tells a sender less, and Kyle chose the walk.
- **At most five hosts.** A domain more than five levels deep, counted up to and including the main domain, starts at the fifth.
- **Trackers.** A host on `TrackerHosts.txt` is left out, and the walk goes on above it.
- **Redirects** may go to any https host with the same main domain, on the usual port and not a tracker's, in place of only the host itself and its `www.`.
- **Shared mailboxes.** 0099's check already matches everything below a listed domain, so it covers every sender whose main domain is listed. It is unchanged, and a test holds the two together.

**Each host is asked once.** `iconHost` in the store holds what each host answered, for every domain at or below it, so a second subdomain asks only the hosts not asked before. Two walks that come to one host at once share its request. `openedDomain` holds what the walk from each sender's domain found and the host it ended at, which is the icon an avatar shows. A sender's domain shows an icon only after its own walk, so mail from a subdomain never opened shows initials even where the main domain's icon is on the phone. Sign-out erases both.

**A host that fails** doesn't end the walk.

- **An icon settles it.** Once a level gives an icon, that sender's domain never walks again, even if a lower host couldn't be reached.
- **No icon settles it only if every host answered.** A timeout, a 5xx, a failed handshake, a bad certificate or a proxy's refusal may be the network's, so that host may still have an icon. The sender's domain stays open, and a walk a day later asks only the hosts that haven't answered.
- **A host DNS doesn't find** counts as having no icon if a host above it answers in the same walk, which shows that the network works. If none does, nothing is kept for it. The error alone can't tell, since a network whose DNS doesn't work gives the same one. An answer kept from an earlier walk isn't proof either.
- **No connection** ends the walk. Nothing above is asked or taken for the answer.

**How many requests.** For each sender's domain in an opened thread:

- **At most 40:** five hosts, two paths each, and three redirects for each path. Without redirects it is 10, and 4 for the usual subdomain of a main domain. Each request has 0106's limits, and at most three run at once.
- **After that, 1 a day** for a subdomain that never answers, on days its mail is opened, since a failure ends the asking of that host. If all five hosts never answer it is 5. A host that redirects or answers its first path before failing can take up to 8. A host is asked at most once a day whichever domains lead to it.

**What it costs.** Kyle accepted that a sender who uses a subdomain for each recipient or each mail learns from the first request who opened which mail, and when, as 0106's "What the site learns" says. Such a sender can already learn it from the mail's images (0063). The company's main domain now also learns that someone opened mail from it.

**The Public Suffix List** tells the main domain. `ios/Pillar/Avatars/PublicSuffixList.dat` is the file from https://publicsuffix.org/list/public_suffix_list.dat, unchanged, fetched on 2026-12-26. Its first lines name its version, `2026-12-23_14-22-00_UTC`, its commit, `fb7b2f6c14cfb03225337305b59adbc9a0fadc1e`, and its licence, the Mozilla Public License 2.0. It is a data file, not a package. At 348 KiB it is under the size for Git LFS (0034).

- **Both sections count,** the private one too, so `someone.github.io` is never taken for GitHub's own. Rules and domains are compared in ASCII form. A top-level domain that isn't listed counts as a suffix, as the list's algorithm says.
- **A missing or damaged file means no request at all.** `PublicSuffixList` holds the file's SHA-256 and reads no other file, since one without `co.uk` would send requests to `co.uk`.
- **When it is read.** Once in a run, by the first walk, off the main thread. Launch doesn't read it.
- **Refreshing it** is by hand, as for Swift packages (0026): fetch the file, replace it, and change the SHA-256 in `PublicSuffixList.swift`, the version and commit in its test, and this paragraph's facts in a new record. An old list can take a newer shared suffix for a company's domain, which then gets a request for an icon and shows it for each owner below it.

**Stores from before this.** A migration keeps each result as that host's answer. An icon stays and still shows. A domain recorded as having none gets its walk at the next open of its mail, and its own host isn't asked again. One that hadn't answered waits out its day.

**Alternatives.** Asking only the main domain is one host for each company, and hides from a sender which subdomain was opened. Asking the main domain first would show the company's icon in place of a product's own. Treating a host DNS doesn't find as an answer at once would settle every sender opened on a network without DNS as having no icon.

**Limits.**

- A lower host that failed is passed for good if the main domain's icon is already on the phone, so on a bad network a subdomain with its own icon can keep the company's until sign-out.
- A subdomain without a DNS entry is looked up once a day, on days its mail is opened, if the hosts above it had already answered that they have no icon. So is a main domain without one, since no host above it can show that it is missing. No site sees those requests, only the DNS resolver.
- One thread with mail from many companies makes the requests above for each.

**Reopen if.** Kyle wants fewer requests or less told to senders, or senders are found to use subdomains to track opens this way.
