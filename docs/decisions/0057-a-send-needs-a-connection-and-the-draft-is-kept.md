# 0057. In M4 a send needs a connection and the draft is kept; M3's one outbox takes sends later

- **Date:** 2026-12-20
- **Source:** Kyle's answer A to PILLAR-D45 (goal PILLAR-117, M4, 2026-12-19); PILLAR-130, which builds compose

**Context.** M4 adds compose, reply and forward (FR-21 to FR-24). The offline queue, the outbox, is M3's (FR-35 to FR-37), and M3 hasn't started. Something has to happen when Kyle taps Send with no connection. PILLAR-D45 offered three answers: (A) Send refuses and keeps the draft; (B) a send-only queue in M4; (C) build M3's outbox first. Kyle chose A.

**Choice.**

- With no connection, Send refuses. The compose sheet says in plain words that the mail needs a connection, sends nothing, and keeps the sheet, its text and the local draft. Nothing is queued, and nothing is sent later on its own: the mail goes only when Kyle taps Send again with a connection. `MailSender` (PillarSync) reports this as `SendError.noConnection`; `ComposeModel` (the app) words it.
- Compose keeps one local draft, written whole to `Application Support/Pillar/Draft.json` on every change (`DraftStore`), never to Gmail's Drafts. It survives the app being killed, is offered when compose opens again, and is deleted on Discard, on a successful send and on sign-out. A file rather than a store table, so the draft needs no migration.
- Each draft has its own id, and the mail's `Message-ID` is made from it, so every send of one draft carries the same id. The draft is marked unconfirmed on disk before each send goes out, so a draft whose send may have reached Gmail is never sent again: one the app was killed during, and one whose outcome is unknown (`SendError.unconfirmed`). A relaunch opens such a draft with Send off, and Kyle checks Sent instead. Only a send that fails for certain (every other `SendError`) clears the mark.
- M3 builds one outbox for sends and triage (FR-35 to FR-37). It can retry an M4 send safely, because each send carries its own `Message-ID` and the send service looks it up (`rfc822msgid:`) before any resend (FOUNDING.md, "Outbox design").

**Reason.** A queue that sends on its own is the outbox, and building half of it in M4 would mean two retry paths to keep in step until M3 replaces one. Refusing keeps M4 small and leaves nothing that sends without a tap. The draft keeps the text, so a refusal loses nothing. Making the `Message-ID` from the draft now means M3's outbox needs no change to M4's sends to retry them safely.

**Reopen if.** M3's outbox lands (then Send with no connection may queue instead of refusing, in a record that supersedes this one), or Kyle finds refusing gets in his way before M3.
