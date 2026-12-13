# 0039. The rules corpus is the specification of the sign-in code and booking rules; the prose in docs/service.md summarises it

- **Date:** 2026-12-12
- **Source:** PILLAR-55, Kyle's choice of Option A; PILLAR-59, from the cold review of PILLAR-29's [PR 14](https://github.com/ky1ejs/pillar/pull/14) (review 6317402954); docs/service.md, "Notification rules"
- **Supersedes:** none. It narrows the promise made by PILLAR-29's criterion 3, as scoped after PILLAR-30, that the docs describe each sign-in code and booking pattern exactly.

**Context.** Rules 7 and 8 (sign-in codes and bookings) read the subject alone and are about a dozen regular expressions with a veto for offers. PILLAR-29's criterion 3 asked `docs/service.md` to describe each pattern exactly. Seven reviews of PR 14 each found a new mismatch between the prose and the patterns, because prose can't state a dozen interacting expressions exactly, and each fix of the prose opened another.

**Choice.** The corpus is the specification: `TestSubjectCorpus` in `service/internal/rules/rules_test.go`, where each row is a subject with the decision it gets, and the known-misjudgement rows are pinned at today's answer. `docs/service.md` gives each rule's intent and a few subjects quoted from the corpus, and says it is not exhaustive. Where the prose and the corpus differ, the corpus is the authority. A change to the rules changes the corpus first; the prose is updated to match only where its intent or quoted examples are now wrong.

**Reason.** A test can be run and fail; prose describing a dozen patterns can only be reviewed, and seven reviews each found it wrong in a new place. Making the test the authority ends that loop and costs nothing the service does, since the behaviour was always what the patterns do.

**Reopen if.** [PILLAR-54](https://github.com/ky1ejs/pillar/pull/58) makes the docs' rules checkable by a test (for example by checking the examples the prose quotes against the corpus). The docs can then be held to the exact description again, and this record can be superseded.
