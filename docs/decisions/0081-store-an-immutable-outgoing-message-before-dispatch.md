# 0081. Store an immutable outgoing message before dispatch

- **Date:** 2026-12-24
- **Source:** PILLAR-168 and PILLAR-169 under M3 (FR-35 to FR-37)
- **Supersedes:** [0057](0057-a-send-needs-a-connection-and-the-draft-is-kept.md)

**Context.** Compose keeps one editable draft and manages its files separately. An outgoing message needs its own lifetime so that editing a new draft, removing cached mail, or relaunching cannot change the bytes accepted for a send.

**Choice.** Build the RFC 5322 message once, then insert its complete bytes, draft identity, Message-ID and Gmail thread ID in one SQLite transaction before calling Gmail. The message contains the required attachment bytes. Compose resolves a forward's references through the existing cache before this handoff. If a file or reference cannot be read, compose keeps the draft and reports the attachment failure. The outbox row has no dependency on the original message or its cached parts.

An outgoing row without a recorded outcome may already have reached Gmail. It survives reopen and prevents another send using the same draft ID. Recording a definitive refusal or delivery releases the MIME bytes in the same transaction. Compose uses a refusal to reopen the draft for manual retry, and a delivery to remove the sent draft. A manual Send can replace a refused record atomically. Local cleanup retries on launch and refresh, deleting settled records once their draft is gone. An unresolved send keeps its snapshot until the user explicitly discards that draft or signs out. Draft changes and automatic draft-file cleanup cannot touch those unresolved bytes. Discard keeps the draft available until its outgoing row is deleted. Sign-out keeps the session record until the database wipe succeeds, so launch or sign-in can retry the cleanup.

PILLAR-169 owns reconnect replay and the feedback for accepting mail while offline. Until that lands, a send refused for lack of a connection still leaves an editable draft. PILLAR-168 adds no new automatic resend path.

**Reason.** The stored bytes freeze the outgoing content, including headers, attachments and MIME boundaries. The same transaction covers the identity and every byte required to send. A separate send table keeps these records independent of triage actions and attachment-cache eviction, while sign-out erases both from the account's store.

**Reopen if.** The reconnect worker needs a different durable state transition or the app supports keeping more than one account's mail in the same store.
