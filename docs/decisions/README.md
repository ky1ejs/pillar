# Decision records

One short file per settled choice: its context, the choice, the reason, the date and what would reopen it. Read this index and open only the records your task touches.

To add one, take the next number, name the file `NNNN-short-title.md`, and add a line here. A changed decision gets a new record that supersedes the old one. The new record names the one it supersedes, and the old record stays as it is. In this index, mark the old record's line "superseded by NNNN". A choice that is still open stays in `FOUNDING.md`'s "Open decisions" until it is decided.

Each record cites its source. A "Reopen if" condition marked "(proposed)" is the record writer's suggestion, not something the source states.

| No. | Decision | Date |
|---|---|---|
| [0001](0001-full-client-no-sidecar.md) | Build the full client, with no sidecar stage | 2026-12-11 |
| [0002](0002-name-and-bundle-id.md) | Name Pillar, bundle ID `dev.kylejs.pillar` | 2026-12-11 |
| [0003](0003-one-public-monorepo.md) | One public repo for the service and the app | 2026-12-11 |
| [0004](0004-tracker-orca.md) | Track work in Orca | 2026-12-11 |
| [0005](0005-where-the-loop-and-ci-run.md) | The loop runs on the owner's Mac; CI runs on GitHub's hosted runners (keeping the Mac's runners off the repo superseded by 0050) | 2026-12-11 |
| [0006](0006-first-goal-scope.md) | The first goal: service, app core, sign-in and Bugger | 2026-12-11 |
| [0007](0007-loop-limits.md) | What the loop must not touch, and what needs the owner's yes | 2026-12-11 |
| [0008](0008-service-own-process-and-token.md) | The service is its own process with its own sealed token | 2026-12-11 |
| [0009](0009-ignore-digest-label.md) | The notification rules ignore mail carrying the Digest label (superseded by 0045) | 2026-12-11 |
| [0010](0010-drop-gmail-important.md) | Gmail's IMPORTANT label is not a notification signal | 2026-12-11 |
| [0011](0011-vip-list-file.md) | The VIP list is a file in the sandbox, in Keep.md's format | 2026-12-11 |
| [0012](0012-poll-every-30-seconds.md) | The change feed polls Gmail every 30 seconds | 2026-12-11 |
| [0013](0013-local-store-grdb.md) | The app's local store is GRDB over SQLite | 2026-12-11 |
| [0014](0014-tailnet-only-https.md) | The phone reaches the service over tailnet-only HTTPS | 2026-12-11 |
| [0015](0015-one-sign-in-in-the-app.md) | One sign-in, in the app | 2026-12-11 |
| [0016](0016-nas-pulls-attested-images.md) | A merge reaches the NAS by the NAS pulling an attested image | 2026-12-11 |
| [0017](0017-bugger-reports-to-orca.md) | Bugger reports go through the service to an Orca task (screenshot rule superseded by 0041) | 2026-12-11 |
| [0018](0018-approvals.md) | Main needs one approval; a GitHub App approves admins' pull requests (superseded by 0028) | 2026-12-11 |
| [0019](0019-layout-and-scripts.md) | Layout: `service/`, `ios/`, and one script per CI job in `scripts/` | 2026-12-11 |
| [0020](0020-merge-commits.md) | Pull requests merge with merge commits | 2026-12-11 |
| [0021](0021-loop-defaults.md) | The loop's working defaults | 2026-12-11 |
| [0022](0022-dependency-googlesignin-ios.md) | Dependency: GoogleSignIn-iOS | 2026-12-11 |
| [0023](0023-dependency-bugger.md) | Dependency: Bugger 2.0.0 (superseded by 0091) | 2026-12-11 |
| [0024](0024-dependency-xcodegen.md) | Dependency: XcodeGen | 2026-12-11 |
| [0025](0025-dependency-modernc-sqlite.md) | Dependency: modernc.org/sqlite | 2026-12-11 |
| [0026](0026-swift-packages-bumped-by-hand.md) | Swift packages are bumped by hand, not by Dependabot | 2026-12-12 |
| [0027](0027-pr-labels-by-area.md) | Pull requests are labelled `ios`, `service` and `ci` by the paths they change (`labeler.yml` and `api/` always giving both labels superseded by 0092) | 2026-12-12 |
| [0028](0028-review-gate.md) | The review gate replaces the `loop-review` check and the Auto-approve workflow | 2026-12-13 |
| [0029](0029-testflight-from-github-runner.md) | TestFlight builds upload from GitHub's macOS runner, not the mac studio (its signing superseded by 0031) | 2026-12-13 |
| [0030](0030-upgraded-databases-with-a-wrong-clock-unsupported.md) | Databases upgraded from before migration 7 with a wrong clock in their history are not supported | 2026-12-13 |
| [0031](0031-testflight-signs-with-match.md) | TestFlight builds sign with fastlane match, not cloud signing with an Admin key | 2026-12-13 |
| [0032](0032-dependency-fastlane.md) | Dependency: fastlane | 2026-12-13 |
| [0033](0033-dependency-ruby-and-bundler.md) | Dependency: Ruby and Bundler | 2026-12-13 |
| [0034](0034-git-lfs-for-large-binaries.md) | Video, audio and binaries of 512 KiB or more go in Git LFS, checked by `test-scripts` (where the check runs superseded by 0037) | 2026-12-13 |
| [0035](0035-app-identity-and-splash.md) | The app's identity: a pillar box icon, brass controls with red kept for errors, and a splash that posts a letter | 2026-12-13 |
| [0036](0036-openapi-contract-and-generators.md) | One OpenAPI document defines the API between the app and the service; oapi-codegen and swift-openapi-generator generate from it | 2026-12-13 |
| [0037](0037-git-lfs-check-own-job.md) | The Git LFS check runs as its own `git-lfs` job; `test-scripts` keeps running it until `git-lfs` is required | 2026-12-13 |
| [0038](0038-ci-tests-only-changed-targets.md) | CI tests only the targets a change touches; the API contract selects both (unmapped-scripts rule superseded by 0042; how `test-ios` selects the app and skips superseded by 0052; `api/*` selecting both, and jobs that start only to skip, superseded by 0092) | 2026-12-13 |
| [0039](0039-rules-corpus-is-the-specification.md) | The rules corpus is the specification of the sign-in code and booking rules; `docs/service.md` summarises it | 2026-12-12 |
| [0040](0040-app-client-generated-with-swift-openapi-generator.md) | The app's client is generated by swift-openapi-generator run as a pinned tool, committed, and checked by hashes in test-ios | 2026-12-13 |
| [0041](0041-bugger-screenshots-go-to-orca.md) | Bugger screenshots go to Orca as task attachments and leave the NAS | 2026-12-13 |
| [0042](0042-ci-changed-unmapped-scripts-select-everything.md) | A script `ci-changed` doesn't name selects every target (supersedes 0038's unmatched-path rule for `scripts/`) | 2026-12-14 |
| [0043](0043-dead-code-check.md) | CI fails on dead code; the service is checked with Go's `deadcode`, in the `dead-code-service` job (its own workflow and how it selects the service superseded by 0092) | 2026-12-14 |
| [0044](0044-responses-open-requests-closed.md) | The API document leaves the schemas the service only sends open to extra fields, and keeps the ones it receives closed | 2026-12-14 |
| [0045](0045-bulk-mail-from-the-message-itself.md) | The notification rules tell bulk mail from the message itself, not from the Digest label (supersedes 0009) | 2026-12-13 |
| [0046](0046-dead-code-check-ios.md) | The app is checked for dead code with Periphery, on a Release build's index store, in the `dead-code-ios` job (how it selects the app and skips superseded by 0052; its workflow superseded by 0092) | 2026-12-14 |
| [0047](0047-mail-views-are-blacked-out-in-bug-report-screenshots.md) | Mail views are blacked out in bug report screenshots, except while a sheet fully covers them | 2026-12-14 |
| [0048](0048-test-ios-build-cache.md) | CI's `test-ios` job caches the Swift packages and the launch check's Release build (what is cached superseded by 0049) | 2026-12-14 |
| [0049](0049-test-ios-keeps-package-state-and-caches-derived-data.md) | `test-ios` keeps the package state while it agrees with `Package.resolved`, and CI caches the tests' DerivedData (supersedes 0048 for what is cached) | 2026-12-14 |
| [0050](0050-macos-jobs-choose-the-mac-studio-or-github.md) | The macOS jobs run on the Mac Studio or GitHub's runner, as `mac-runner.yml`'s runner job chooses (supersedes 0005's "The Mac's own CI runners stay off this repo") | 2026-12-19 |
| [0051](0051-test-ios-cache-per-runner.md) | CI's `test-ios` job keeps a build cache for each runner (changes 0048's key) | 2026-12-19 |
| [0052](0052-app-selection-decided-on-linux.md) | A Linux job decides whether the app is touched, before `test-ios` and `dead-code-ios` take a macOS runner (supersedes how 0038's `test-ios` and 0046's `dead-code-ios` select the app and skip; adds a `needs` to 0050's jobs; `app-changed.yml` superseded by 0092) | 2026-12-19 |
| [0053](0053-attachment-bytes-cached-on-disk.md) | Attachment and inline image bytes are cached on disk by message and part, and dropped with their message; inline images are fetched at sync up to 5 MB or when their message opens, attachments on a tap (PILLAR-D46), served to the web view by `cid:`, and opened in Quick Look under a safe name (PILLAR-125, sync fetch ahead detailed in 0071) | 2026-12-19 |
| [0054](0054-html-mail-blocks-remote-content-with-a-rule-list-and-a-policy.md) | HTML mail renders in a web view with scripts off; remote content is blocked by a content rule list and a content security policy both (what they block, and its seam for a tap, superseded by 0063) | 2026-12-19 |
| [0055](0055-finished-sync-recorded-before-migration-v3.md) | A finished sync is recorded before migration v3 drops the history id, so a synced empty inbox still reads as synced | 2026-12-20 |
| [0056](0056-offline-search-is-an-fts5-index-in-the-store.md) | Offline search is an FTS5 index in the store, over inbox threads by default (filling the index in v6 superseded by 0059) | 2026-12-20 |
| [0057](0057-a-send-needs-a-connection-and-the-draft-is-kept.md) | In M4 a send needs a connection: Send with none refuses and keeps the local draft; M3's one outbox can retry M4 sends by their `Message-ID` (superseded by 0081) | 2026-12-20 |
| [0058](0058-attachment-cache-is-capped-at-256-mib.md) | The attachment cache is capped at 256 MiB, evicting the least recently opened files first and keeping inbox mail's inline images (extends 0053, fetch-ahead check timing updated in 0077) | 2026-12-20 |
| [0059](0059-search-index-filled-after-launch.md) | Mail stored before the search index is indexed after launch, not by migration v6 (supersedes 0056's rule that v6 fills the index) | 2026-12-20 |
| [0060](0060-odd-mail-fits-the-screen-and-decodes-by-its-bytes.md) | HTML mail wider than the screen is zoomed out to fit it; a text part's charset is read from its bytes as well as its label (follows 0054; stripping viewport tags before load superseded by 0073) | 2026-12-20 |
| [0061](0061-search-scope-inbox-by-default-all-mail-switch.md) | Search looks through the inbox by default; one All Mail switch, off at every session, widens it to all stored mail but Trash and Spam; offline search matches plain words (PILLAR-136; placement and query redaction superseded by 0074) | 2026-12-20 |
| [0062](0062-replies-are-filled-in-by-rules-and-kept-in-the-one-draft.md) | A reply or forward is filled in by `ReplyRules` (From, recipients, subject, threading, quote) and kept in compose's one draft with its thread, so one refused offline still lands in its thread | 2026-12-20 |
| [0063](0063-https-images-load-and-likely-tracking-pixels-stay-blocked.md) | HTML mail loads its https images at once with no tap; likely tracking pixels (declared 1 by 1 or smaller, hidden, or at a host on `TrackerHosts.txt`) and all other remote content stay blocked (PILLAR-D55 B over PILLAR-D44 A; supersedes 0054's blocking part; how a pixel is kept from loading, the rule list, the policy's `img-src`, the kinds WebKit loads as images and the Limits line on `<svg>` and `<math>` superseded by 0069; caching and offline limit superseded by 0072) | 2026-12-20 |
| [0064](0064-mail-stored-before-the-charset-fixes-is-fetched-again.md) | Mail stored before the charset fixes is fetched again by the full sync migration v8 owes for the inbox and a pass after it for every message that sync left (extends 0060; per-message failure handling superseded by 0078) | 2026-12-20 |
| [0065](0065-ios-warnings-fail-the-test-run.md) | Compiler warnings in the app's code and runtime warnings the tests record fail `scripts/test-ios`, after every test has run (`scripts/check-ios-warnings`) | 2026-12-20 |
| [0067](0067-draft-attachments-are-files-beside-the-draft.md) | A draft's attachments are files beside it, removed with it; a forward fetches the original's attachments through the cache at Send; Gmail's 25 MiB limit is checked before any fetch | 2026-12-20 |
| [0068](0068-html-mail-is-laid-out-as-safari-lays-it-out-with-system-defaults.md) | HTML mail is laid out as Safari lays out the same markup: a doctype behind comments stays first, the body keeps its margin, a declared image height holds its box; a mail that sets no font or link colour gets the system font and the app's tint (PILLAR-154; follows 0054, 0060, 0063) | 2026-12-20 |
| [0069](0069-tracking-pixels-are-decided-from-webkits-dom-and-images-load-through-the-app.md) | Tracking pixels are decided from WebKit's own DOM by a check in the app's content world; nothing remote loads in the web view, and allowed images load through the app's `pillar-image:` scheme by a per-load token (PILLAR-D58 B; supersedes parts of 0063, and corrects its tracker list count to all 19 hosts, PILLAR-D56 A; caching and offline limit superseded by 0072, queue policy superseded by 0075) | 2026-12-20 |
| [0070](0070-all-mail-asks-gmail-and-fetches-what-it-opens.md) | With All Mail on and a connection, search also asks Gmail with the text as typed and merges its threads in; a result out of the inbox is fetched whole and stored as it opens (PILLAR-137; extends 0061) | 2026-12-20 |
| [0071](0071-sync-fetches-inbox-inline-images-ahead.md) | Sync fetches inbox mail's inline images of at most 5 MB into the attachment cache after it stores the mail, three at a time, through the cache an open message uses (extends 0053) | 2026-12-20 |
| [0072](0072-remote-images-are-cached-on-disk.md) | Approved remote images are cached on disk by URL, with a 256 MiB LRU limit and sign-out invalidation; cached images open offline (PILLAR-155, PILLAR-D57 B; extends 0069) | 2026-12-23 |
| [0073](0073-the-apps-viewport-is-restored-from-webkits-dom.md) | The app restores its viewport from WebKit's parsed DOM in its own content world, before measuring the mail (PILLAR-D58 B; supersedes 0060's strip before load) | 2026-12-24 |
| [0074](0074-inbox-search-uses-the-system-toolbar.md) | Inbox search uses the system toolbar, and Bugger blacks out the active search surface (PILLAR-174; partly supersedes 0061) | 2026-12-24 |
| [0075](0075-remote-image-slots-take-turns-by-page.md) | Waiting pages take turns at the six shared remote image fetch slots (supersedes 0069’s waiting policy) | 2026-12-24 |
| [0076](0076-cid-image-candidates-use-rendered-references.md) | CID candidates include responsive source sets and image-named generic parts with a byte check before serving. Identical in-message calendar copies share one row (PILLAR-179, extends 0053 and 0071) | 2026-12-24 |
| [0077](0077-prefetch-checks-the-attachment-limit-once.md) | Fetch ahead checks the attachment cache eviction limit once after a pass (updates the check timing in 0058 and extends 0071) | 2026-12-24 |
| [0078](0078-redecode-skips-permanent-message-failures.md) | Redecode skips permanent per-message failures while transient failures and cancellation keep the batch owed (partly supersedes 0064) | 2026-12-24 |
| [0079](0079-inbox-keeps-its-navigation-bar-expanded.md) | The inbox keeps its navigation bar expanded to preserve the scroll position on opening a thread (extends 0074) | 2026-12-24 |
| [0080](0080-inbox-and-thread-share-inline-navigation-titles.md) | Inbox and thread use inline navigation titles so iOS does not move the visible inbox while it opens a thread (extends 0079) | 2026-12-24 |
| [0081](0081-store-an-immutable-outgoing-message-before-dispatch.md) | Store the full outgoing message and its identity before dispatch (supersedes 0057, extended by 0088) | 2026-12-24 |
| [0082](0082-archive-replay-keeps-retry-state-with-the-intent.md) | Archive replay persists backoff and parked state, and the inbox offers a retry after a permanent refusal (PILLAR-162) | 2026-12-24 |
| [0083](0083-replay-trash-and-label-edits-by-message.md) | Target explicit messages for trash and label replay, preserving replies and cancelling unsent inverses (PILLAR-163) | 2026-12-24 |
| [0085](0085-inbox-swipes-keep-the-touched-thread.md) | A swipe uses the existing inbox row touch recognizer to keep the thread it started on while sync reorders the inbox (PILLAR-164) | 2026-12-24 |
| [0086](0086-batch-bulk-mailbox-edits.md) | Group the per-thread receipts of a bulk action and partition Trash by reply safety (PILLAR-165) | 2026-12-24 |
| [0087](0087-queue-snooze-delivery-to-gmail-and-the-service.md) | Queue Gmail snooze edits before service delivery, with independent retry after Gmail accepts the edit (PILLAR-166) | 2026-12-25 |
| [0088](0088-queue-unsent-mail-and-reconcile-uncertain-delivery.md) | Queue definitely unsent mail for Gmail replay and use Sent receipts to reconcile ambiguous attempts (extends 0081) | 2026-12-25 |
| [0089](0089-inbox-swipe-commit-follows-release-distance.md) | Inbox swipe commitment follows the release distance at 40% of the row width, and the departure animation runs independently of the durable queue (PILLAR-214, extends 0085, threshold superseded by 0095) | 2026-12-25 |
| [0090](0090-compose-is-a-focus-layout-not-a-form.md) | The compose sheet is one scrolling column, not a `Form`: To and subject rows (at most 88 pt together at the default size) over a full-height message, Cc and Bcc on demand (PILLAR-202) | 2026-12-25 |
| [0091](0091-dependency-bugger-2-1-0.md) | Dependency: Bugger 2.1.0, with its app logs left off (supersedes 0023; photo picker superseded by 0097) | 2026-12-25 |
| [0097](0097-bug-reports-take-photos-and-dictation.md) | Bug reports can carry pictures picked from the photo library and text dictated on the device (partly supersedes 0091) | 2026-12-25 |
| [0092](0092-one-diff-check-picks-jobs-and-labels.md) | One `changes` job in `ci.yml` decides which jobs run; pull request labels come from the same mapping; only the API contract selects both sides (supersedes parts of 0027, 0038, 0043, 0046 and 0052) | 2026-12-25 |
| [0093](0093-recipient-index-of-every-stored-address.md) | The store indexes every address in stored mail, one row per message and role, kept by `apply` and the cascade and filled after launch in batches; the ranking reads sentness from labels and send-as when it queries (PILLAR-235; ranking read superseded by 0103) | 2026-12-25 |
| [0094](0094-merge-scheduler-snoozes-into-the-local-list.md) | Merge scheduler snoozes into the local list while preserving pending local edits (PILLAR-167) | 2026-12-25 |
| [0095](0095-inbox-swipes-arm-at-one-third.md) | Inbox Archive and Trash arm at one third of the row width (PILLAR-236, supersedes the threshold in 0089, feedback updated by 0096) | 2026-12-25 |
| [0096](0096-inbox-swipe-rearming-and-scroll.md) | Inbox swipes give a light impact every time they arm and pause touch scrolling once horizontal intent is confirmed (PILLAR-246, updates 0095, feedback updated by 0097) | 2026-12-26 |
| [0097](0097-inbox-swipe-disarm-haptic.md) | An active Inbox swipe gives a soft impact every time it disarms (PILLAR-247, updates 0096) | 2026-12-26 |
| [0098](0098-avatar-sender-is-read-with-the-row.md) | A thread's avatar sender (its newest message the account didn't send) is worked out when its row is read, by the index on `message(threadId)`, with no stored column; the avatar is on the right of the row and adds no height to it (PILLAR-238, PILLAR-D99) | 2026-12-25 |
| [0099](0099-domain-icons-wait-for-an-opened-mail-that-gmail-verified.md) | A domain is eligible for an icon only once a mail from it that Gmail's own `Authentication-Results` header says passed DMARC has been opened; shared mailbox domains never are; the verdict is never shown (PILLAR-241, PILLAR-D96 A) | 2026-12-25 |
| [0100](0100-inbox-swipes-keep-horizontal-intent.md) | Once an Inbox drag locks horizontally, vertical drift no longer affects its one-third release threshold (PILLAR-249, updates direction and arming in 0095 and 0096, threshold superseded by 0122) | 2026-12-26 |
| [0102](0102-recipient-suggestions-come-from-the-local-recipient-index.md) | Compose's recipient suggestions come from the local recipient index only, matched by a prefix of the address, its domain or a word of a name, one row per address, newest mail first, with a stale lookup's answer dropped (PILLAR-205; reads 0093; newest-first order superseded by 0103) | 2026-12-25 |
| [0103](0103-recipient-suggestions-rank-the-emailed-first.md) | Recipient suggestions rank the addresses the account emailed (To or Cc of mail that isn't a draft and has `SENT` or is from a sendable address) first, by send count then last send, then everyone else by newest mail. Migration `recipient ranking: one row per address, with its sends` stores each row's sentness and a per-address table kept by triggers, which the lookup reads (PILLAR-206; replaces the order in 0102, supersedes 0093's ranking read) | 2026-12-26 |
| [0104](0104-recipient-fields-are-chips-over-the-kept-text.md) | To, Cc and Bcc are chips over the text the draft keeps: names from the picked suggestion or the local lookup, invalid text kept as an error chip, a tap to select and a second to edit, Backspace to select and remove (PILLAR-208; reads 0102) | 2026-12-26 |
| [0105](0105-contacts-are-optional-in-recipient-suggestions.md) | Compose's suggestions also come from iOS Contacts once allowed, behind `ContactsProviding`, read on the phone at lookup time and never kept; a "Suggest from Contacts" row at the end of the list is the only place that asks; contacts follow stored mail's people, by name (PILLAR-207; extends 0102; usage text superseded by 0108) | 2026-12-26 |
| [0106](0106-domain-icons-come-once-from-the-senders-own-domain.md) | A company's icon is asked for once, from its own domain, after its verified mail is opened: two well-known paths, redirects only within the domain, the answer kept until sign-out, and no icon service (PILLAR-242, PILLAR-D96 A; builds on 0069, 0072 and 0099; a contact's photo from 0108 comes first; the hosts asked and the redirects allowed superseded by 0109) | 2026-12-26 |
| [0108](0108-contact-photos-are-optional-and-kept-in-memory-only.md) | Avatars show the iPhone contact's photo once Contacts is allowed, read on the phone and kept in memory only; the inbox never asks, a "Show contact photos" row in Settings does; the usage text covers both uses (PILLAR-240, PILLAR-D97 A; extends 0105) | 2026-12-26 |
| [0109](0109-domain-icons-walk-up-to-the-companys-main-domain.md) | A domain icon is looked for at the sender's domain, then at each parent up to the company's main domain, by a bundled Public Suffix List refreshed by hand; each host is asked once for all the domains below it, and a host that fails doesn't end the walk (PILLAR-243, PILLAR-D103; extends 0106) | 2026-12-26 |
| [0120](0120-mailto-links-open-compose.md) | `mailto:` links open compose filled in, after offering a kept draft; the default mail app entitlement is added only once Apple grants it (extends 0062) | 2026-12-24 |
| [0121](0121-a-mail-made-for-phones-has-its-wide-boxes-capped.md) | A mail whose viewport asks for the device's width has its too-wide boxes capped to their parents before any zoom, all or nothing (PILLAR-251, extends 0060 and 0073) | 2026-12-26 |
| [0122](0122-inbox-swipes-shorter-when-fast.md) | Inbox swipes arm at 30% of the row width, or 26% with fast outward travel (PILLAR-254, supersedes the threshold in 0100) | 2026-12-26 |
