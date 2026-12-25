# 0097. A domain is eligible for an icon only once a mail from it that Gmail verified has been opened

- **Date:** 2026-12-25
- **Source:** PILLAR-241 (goal: sender avatars), the first part of the safeguards in PILLAR-D96, answer A.

**Context.** The app will show a company's icon, fetched from the sender's own domain, as its avatar (PILLAR-D96). Anyone can write any From address, so an icon chosen by that address alone would dress up a forgery. The fetch also tells the domain's server that someone at this address looked, so it must follow something the user did.

**Choice.**

- **What is stored.** Each message has a verdict in `message.dmarcVerdict`: `pass`, `notPass` or `unknown`, and null when it was never read, which reads as unknown. The table `openedDomain` holds each verified company domain whose mail was opened, in lower case, with the date of the first open. Sign-out erases both with the rest of the store.
- **Which header is trusted.** Only `Authentication-Results`, and of those only the first whose authserv-id is `mx.google.com`. A pass is `dmarc=pass` with one `header.from` equal to the From address's domain, ignoring case. Any other result in that header is `notPass`. No such header is `unknown`, as with mail the account sent.
- **How it is read.** `AuthenticationResults` follows RFC 8601's grammar for comments, quoted strings and folds. Gmail's header quotes text the sender chose, such as the envelope address, so searching it for `dmarc=pass` could find the sender's own words. A header with an unclosed comment or quote, or with two DMARC results, is `notPass`.
- **Mail stored before this.** Opening its thread asks Gmail for that header alone, once per message (`messages.get`, `format=metadata`, `metadataHeaders=Authentication-Results`). A message found to have none is stored as `unknown`, so it isn't asked for again. A failure stores nothing and shows nothing, and the next open asks again.
- **What counts as opening.** A thread on screen in `ThreadView` while the app is active, including a message or a verdict that arrives meanwhile. Listing, scrolling, searching, syncing and notifications record nothing, and neither does a sync into a thread left on screen behind another app.
- **Which domains count.** The From domain of a shown message with a pass that the account didn't send: no `SENT` label, and not from an address it may send from (as decision 0093 decides it). Domains on `SharedMailboxDomains.txt`, where anyone can have an address, and their subdomains never count. If that file can't be read, nothing is recorded.
- **What it is for.** The verdict and the list only gate the domain icon. Neither is ever shown: no badge, no warning, no text. An icon's absence means nothing about a mail.

**Reason.** Gmail has already checked DMARC on receipt, with the sending server's IP address, which the app never sees. RFC 8601 section 4.1 has the receiving server put its header above the rest of the message, and section 5 has it delete headers that claim its own id, so the first one with Gmail's id is Gmail's. Requiring `header.from` to match ties the pass to the address on screen. The domains are recorded in the transaction that reads the messages, so an open that finishes after sign-out finds no message and records nothing.

**Alternative.** Checking DKIM and DMARC in the app needs the raw message, DNS lookups and cryptography, and can't check SPF. Trusting any `Authentication-Results` header would trust the sender. Fetching every stored message's header after launch would ask Gmail about mail nobody opens.

**Limits.** Google documents neither the authserv-id `mx.google.com` nor the order the Gmail API returns headers in, and no real message was read to check. If either assumption is wrong because the id differs, verdicts read `unknown` and icons don't show. If the API returned headers in another order, a forged header could be read as Gmail's; the harm is a wrong icon. A sender whose envelope address breaks out of Gmail's comment could add a DMARC result to a header that has none of its own, with the same harm. A domain written in its own script in From and in its ASCII form in `header.from` reads as `notPass`.

**Reopen if.** A real message shows another authserv-id or order, Google documents either differently, or something other than the icon would use the verdict, which these limits don't allow for.
