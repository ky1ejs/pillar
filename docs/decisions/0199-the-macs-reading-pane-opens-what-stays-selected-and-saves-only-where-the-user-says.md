# 0199. The Mac's reading pane opens what stays selected, and saves only where the user says

- **Date:** 2027-01-02
- **Source:** Orca task PILLAR-273. Its criteria ask for the pane, for Quick Look and a save panel, and for the sandbox's entitlement for files the user selects. The rest is the task author's choice, not Kyle's. Adds to the entitlements in [0125](0125-a-native-mac-app-joins-pillar-on-shared-modules.md) and [0195](0195-the-mac-app-keeps-its-sign-in-in-the-data-protection-keychain.md), to [0164](0164-opening-a-thread-marks-it-read.md)'s rule for the Mac, and to [0196](0196-the-mail-web-views-tests-run-on-both-webkits.md)'s list of what the Mac's web view does.

**Context.** On the iPhone a tap opens a conversation. On the Mac the pane follows the list's selection, so an arrow key held down would load, and mark read, every conversation it passes.

**Choice 1: a conversation opens once it has stayed selected for 200 ms.** macOS as it comes repeats a held key every 83 ms (`NSEvent.keyRepeatInterval`), and quick presses come sooner than 200 ms too, so what they pass isn't loaded and stays unread. What was open stays on screen meanwhile. A click waits the same 200 ms: nothing says whether a change of the selection came from a key, a click or an archive that moved it on. A held key repeats only after 500 ms, so the first conversation it goes to does open.

**Choice 2: opening marks read only in the window in front.** That is SwiftUI's `appearsActive`: with another app or Settings in front, a sync can bring mail nobody has seen into the conversation left open. It is marked once the window is in front again. The window's `scenePhase` stays active throughout, so it can't say.

**Choice 3: what was read in front of the user stays unread when it is made unread.** 0164 asks for this where there is a Mark as Unread, which the Mac gets in 0197. It holds until the conversation is next opened, for the messages that were read before it opened as well as those it marked.

**Choice 4: attachments.**

- One opens in Quick Look from the app's own cache, under the iPhone's safe name.
- A save fetches the bytes first and then asks where, so nobody chooses a place for a file that never comes. The panel gets the safe name and nothing else of the mail's, with the extension in sight.
- Each file shown or saved gets macOS's quarantine mark, as an email attachment. The sandbox marks what the app writes by itself, measured in the app on macOS 27.2: `0086;…;Pillar;`. With the app's own mark it is `0087;…;Pillar;<event>`.

**Choice 5: boxes in a mail that scroll down by themselves are opened to their full height,** in `MailWebView+macOS.swift`. The conversation takes every scroll up or down (0196), so what was below such a box's edge couldn't be reached. Space and Shift-Space go to the conversation too, from the list and from the mail.

**The Mac app's entitlements now:** App Sandbox, outgoing network, files the user selects (`com.apple.security.files.user-selected.read-write`), and the Keychain access group in a build signed with a team. The new one needs no provisioning profile, so it is in both files.

**Cost.** Every click waits 200 ms. A box opened this way can make a mail much longer.

**Alternatives.** Opening at once and waiting only to mark read: each conversation passed would still start a web process and ask for its images, which tells its sender that it was opened. A box that scrolls by itself under the pointer, as in a browser: the thread would stop whenever the pointer crossed one.

**Reopen if (proposed).** The 200 ms is felt on a click.
