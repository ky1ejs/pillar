# 0158. A module's Debug-only text fixtures are raw strings in Swift files, one file each

- **Date:** 2026-12-28
- **Source:** Orca task PILLAR-369, which moves the fake Gmail into `PillarSync`. Its criteria say the 15 odd mails stop being resources and ask for a record of the form they take. The choices are the task author's, not Kyle's. Fills in what [0150](0150-a-modules-debug-only-pictures-are-code-and-the-image-fetch-is-in-pillarsync.md) left open: "Larger fixtures, such as the fake Gmail's, need a way of their own when they move." Follows [0126](0126-the-apps-code-lives-in-one-local-swift-package-of-13-modules.md).

**Context.** The fake Gmail's `odd-mail` mode serves 15 mails that were JSON files in the app target, 32 KB in all. `EXCLUDED_SOURCE_FILE_NAMES` in `ios/project.yml` kept them out of the Release app. That setting doesn't reach into a package, and a package can't leave a resource out by configuration (0150).

**Choice 1: each mail is a raw string literal in a Swift file of its own, inside `#if DEBUG`.** They are in `ios/Modules/Sources/PillarSync/FakeGmail/OddMail/`. The compiler leaves them out of Release with the fake that serves them.

- **Raw (`#"""`), and not indented.** The JSON reads as it did in its file, with its `\"` escapes as they were, and `git diff` shows a change to a mail as a change to its JSON. The literal ends with a blank line, which gives the file's last newline.
- **One file for each mail,** so git follows each one from the JSON file it was, and a new mail doesn't touch the others.
- **Checked by a test.** The compiler takes a literal that isn't JSON, and the fake answers a 404 for a mail it can't read. `OddMailFixturesTests` parses each one and checks that its ids are its number's.

A picture stays base64, as 0150 says: it has no text to read.

**Choice 2: what the app's hosted tests use of the fake is `public`, with what the app uses.** `FakeGmailServer.archiveAttemptCount` and `archivesBeforeHistory`, and what `OddMail` shows, are called only by tests in `ios/PillarTests`. The task's criteria allow it. [0149](0149-the-service-client-and-sign-in-are-three-modules.md) made nothing public for a test and gave the hosted tests doubles of their own; here the fake is the double, and a second one would have to be a second Gmail. The whole type is in `#if DEBUG`, so Release has none of it.

**Alternatives.** Keep the JSON as resources and delete them from the built app in a script: 0150 rejected it, since the project doesn't order the step that copies a package's bundle. A module of its own for the fixtures, which only Debug links: neither XcodeGen's nor SwiftPM's dependencies depend on the configuration, so Release would link it too. Base64, as for the pictures: a diff of a mail would say nothing. Build the mails in code, as mails 13 and 17 to 21 are: the 15 are shaped as Gmail sent them, nested parts and headers included, and rewriting them could change what they test.

**Reopen if (proposed).** SwiftPM lets a resource depend on the configuration, or a fixture is long enough to slow the build or the type checker.
