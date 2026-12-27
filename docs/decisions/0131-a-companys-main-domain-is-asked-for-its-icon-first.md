# 0131. A company's main domain is asked for its icon first, and its icon stands for every verified sender below it

- **Date:** 2026-12-27
- **Source:** PILLAR-291 (goal: sender avatars), from two answers of Kyle's.
  - PILLAR-D103: "Just walk up the subdomains until you find an image".
  - PILLAR-D115, option A, "Published logos, before opening": "Pillar looks up the published logo, then the website icon, at the main domain of each verified sender in the inbox. Closest to Gmail. Senders' logo hosts see a request when mail arrives. Replaces the open-first rule from PILLAR-D96." This record covers only the main domain. The published logo and the lookups before an open are later tasks, so an open is still the only thing that starts a request.
- **Supersedes,** in [0109](0109-domain-icons-walk-up-to-the-companys-main-domain.md): its order ("Why it starts at the full domain"), its rule that a sender's domain shows an icon only after its own walk, its "A host that fails doesn't end the walk" where that host is the main domain, its rule that a host DNS doesn't find has no icon only if a host above it answers, and its "Launch doesn't read it" about the Public Suffix List. 0109's limits on a walk, its redirect rule and its handling of the list stay, and so do [0099](0099-domain-icons-wait-for-an-opened-mail-that-gmail-verified.md), [0106](0106-domain-icons-come-once-from-the-senders-own-domain.md) and [0124](0124-a-redirect-to-a-missing-host-is-no-image-at-that-path.md).

**Context.** Kyle saw that many companies whose logos Gmail and Apple Mail show had none in Pillar. One cause was that an icon belonged to each sender's domain. Mail from a subdomain never opened showed initials, even with the company's icon on the phone.

**Asking.** For mail from `k7f3.mail.shop.example`, the app asks the main domain, `shop.example`, at 0106's two paths. What happens next depends on what it gives.

- **An icon.** No other host is asked, for this sender or any other below `shop.example`.
- **No icon.** The hosts below the main domain are asked from the sender's domain upward, `k7f3.mail.shop.example` and then `mail.shop.example`. The first icon settles that sender's domain. The limit is still five hosts, the main domain among them, and trackers' hosts are left out.
- **DNS doesn't find it.** The hosts below are asked too. The main domain is recorded as having no icon only if one of them answers in the same walk, which shows that the network works. Another subdomain opened within a day has its own hosts asked without asking the main domain again. An answer there doesn't record the main domain as having no icon, since DNS may have been down when it was asked.
- **It can't be reached:** a timeout, a 5xx, a failed handshake, a bad certificate or a proxy's refusal. Nothing below is asked in that attempt and nothing is kept, since the main domain may have an icon. The next attempt is at an open a day later or more.

**A missing host below the main domain.** 0109 took a host DNS doesn't find as having no icon if a host above it answered in the same walk. The main domain now answers before the hosts below it, so any answer in the walk counts, whether it comes before or after. An answer kept from an earlier walk still doesn't.

**Showing.** Beside a message that passed DMARC, the avatar shows the icon the walk for the sender's domain ended at, if the phone holds it. Otherwise it shows the main domain's, whether or not mail from that sender was ever opened. This makes no request. An icon found below a main domain that has none shows only for the senders whose own walk ended there.

- **Shared mailboxes.** A domain at or below one on `SharedMailboxDomains.txt` never shows an icon, even if the main domain above it isn't listed and has one, as with Apple's relay for hidden addresses. If that list can't be read, no icon shows.
- **The Public Suffix List** now tells the main domain for showing too. It is read once in a run, off the main thread, by the first walk or by the first avatar beside verified mail whose own walk gave no icon. That can be while the inbox first appears. No view waits for it: the avatar shows initials meanwhile.

**Reason.** Both answers hold. Asking the main domain first finds an image wherever the walk would. PILLAR-D115's background says why not to start at the subdomain: "Asking only for the company's main domain, never the subdomain, stops the cheaper version of that, a subdomain for each recipient." Such a sender now gets a request at its subdomain only if its main domain has no icon. Where neither answer settles a detail, this takes the reading that makes fewer requests, as 0106 does.

**Stores from before this.** They need no migration. A sender's domain whose walk ended at a subdomain keeps that icon, and a host that has answered isn't asked again.

**Alternatives.** Asking only the main domain tells a sender less still, but finds no image where only a subdomain has one, which PILLAR-D103 asked for. Asking the hosts below a main domain that timed out would tell subdomains about opens on every bad network.

**Limits.**

- A product's own icon at a subdomain no longer shows where its company has one, unless it was found before this.
- A main domain is asked at most once a day while it gives no answer, for all its subdomains together. If it couldn't be reached, a second subdomain opened that day waits. If DNS didn't find it because the network's DNS was down, a second subdomain opened that day can settle on its own icon, though the main domain has one.
- If DNS stops working after the main domain has answered that it has no icon, a host below it that exists can be recorded as having none until sign-out.

**Reopen if.** Senders' own icons are missed at subdomains, or companies whose main domain can't be reached turn out to be common.
