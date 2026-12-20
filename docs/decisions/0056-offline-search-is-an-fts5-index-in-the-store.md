# 0056. Offline search is an FTS5 index in the store, over inbox threads by default

- **Date:** 2026-12-20
- **Source:** PILLAR-135 (goal PILLAR-117, M4); the scope is the design Kyle confirmed in PILLAR-D43

**Context.** FR-28 to FR-30 need search over the mail on the phone: inbox threads by default, everything stored with the All Mail switch, and working offline. Decision 0013 chose GRDB partly for SQLite's full-text search. Bodies are stored as decoded text per part (`messagePart`); HTML-only mail has no text part.

**Choice.**

- Migration v6 adds an FTS5 table, `messageSearch`, with one row per message and the message row's rowid as its own. Its columns are the subject, the sender's name and address, the To and Cc names and addresses, and the body: the `text/plain` parts, or else the `text/html` parts turned to text by `HTMLText`, which moved from the app's `MessageText` into PillarStore so the store and the app share one copy. Attachments are not indexed. v6 fills the table for mail already stored.
- `MailStore.apply` rebuilds the row of every message it writes or whose body parts it replaces, in the batch's transaction. A trigger on `message` deletes the row when the message goes, cascades and sign-out included.
- The tokenizer is `unicode61` with `remove_diacritics 2`, and text is put in Unicode NFC before indexing and before a query, so matching ignores case and accents. Chinese and Japanese text has no spaces to split on: a run of those characters is one word, found by its start only. Korean, written with spaces, is found by word.
- `MailStore.search` splits the user's text into words at every character that is not a letter, digit or combining mark, and passes each word to FTS5 quoted, with a prefix star. Every word must match. Nothing the user types reaches FTS5 as syntax.
- Scope **inbox** (the default) returns threads the inbox shows. Scope **everything stored** returns every stored thread. In both, a thread matches only through a message it shows: a message in Trash or Spam, or a draft, never brings in its thread, so a thread whose every message is in Trash or Spam never appears. Results are inbox rows, newest message first, each thread once.
- The query walks the threads newest first, by the inbox index or by a new index on `thread (lastMessageDate, id)` for everything stored, and stops at the limit, checking each thread's messages against the matching rowids. Collecting every matching thread and sorting them took 57 ms for a word in all 55,000 messages of the performance fixture; the walk takes about 7 ms for that word and about 10 ms for a rare one, which walks every thread.

**Reason.** FTS5 ships in the system SQLite, so it needs no new dependency, and an index kept in the same transaction as the messages can't drift from them. The rowid link makes the delete a primary key lookup. `unicode61` is SQLite's own Unicode tokenizer; the `trigram` tokenizer would find the middle of a CJK run but can't match words shorter than three characters, which most Chinese and Japanese words are, and `icu` isn't in the system SQLite. Quoting each word is the one way to give FTS5 user text that can't be read as its query language. The table keeps its own copy of the indexed text, which costs space but keeps the index readable for tests and repairs; a contentless table would need SQLite's `contentless_delete`, and the body text it would index isn't stored as a column anywhere to point an external-content table at.

**Reopen if.** Search needs to find words inside a CJK run (a tokenizer with a dictionary, or trigram beside unicode61), ranking beyond newest first, or Gmail's search operators offline. A later migration that changes the indexed columns must index with code of its own, since v6 calls the live `SearchIndex.reindex`.
