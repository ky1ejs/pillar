# 0162. The pages of the mails read last are kept loaded

- **Date:** 2026-12-28
- **Source:** Kyle's report on 2026-12-28, with recordings of Pillar and Apple Mail opening the same mail twice; follows [0072](0072-remote-images-are-cached-on-disk.md), whose task (PILLAR-155) was for images to show at once on re-open.
- **Changes:** 0069 and 0072 say the check runs on every open. It runs on every load; a kept page is opened again without a load. The rest of both is unchanged.

**Context.** On Kyle's iPhone, a mail opened again showed its text at once and its logo about 0.3 s later, though the logo was on disk. Mail showed both in the first frame. Each open made a new `WKWebView`, which starts a web content process, parses the mail, runs the image check, asks for each image again and draws it after the text. Reading the images was not the slow part: on the simulator, eight images from the disk cache arrived within about 20 ms of the mail's text. What held the logo back for 0.3 s on the phone was not measured further.

**Choice.** `KeptMailPages`, which the app makes once beside its `MailModel` and hands to the views through the environment, keeps the web views of the last 4 HTML messages whose view has gone. A message opened again with the same ID, HTML and inline parts, at the same system text size, gets its page back, with its height known before the first layout. A reader's pinch zoom is undone, so the mail opens at its normal size, as a new page does.

- **Which pages.** Only a page that finished loading, was measured, and got every image it asked for. A mail opened offline is loaded again, so its images are retried, as before.
- **A thread that is still closing.** SwiftUI lets go of a popped view about 0.5 s after the pop starts, and a mail can be tapped again before that. The page is then taken from the closing thread. Each page records the view that has it, so the closing one can't hand it back or change it later.
- **When they go.** All of them at sign-out, through a hook on `MailModel` that making the pages installs, and at a memory warning. Sign-out also advances a generation, so a page still on screen then is never kept. A kept page whose content process iOS ends is dropped, not loaded again.
- **Privacy.** A kept page passed the check when it loaded and makes no new request, so a sender learns nothing from a second open.

**What it is worth.** On the simulator, from the push to the image drawn: 825 to 1,303 ms with a new page, 18 to 39 ms with a kept one (three or four opens each). Not measured on a phone.

**Limits.** The first open of a mail, and one opened after 4 others or after a relaunch, still draws its text before its images. So does every open of a mail with an image that never arrives, such as one its sender has taken down. The memory 4 pages take on a phone wasn't measured.

**Alternatives.**

- Hold the mail back until its cached images are drawn: no late image, but the whole mail comes later, and Mail shows it at once.
- Keep decoded images in memory: a new page still starts a process and asks for each image after its text is laid out.
- Load the inbox's top mails before they are opened: it would also speed up a first open, but loading a mail's images tells its sender it was opened, so it could only be done for images already on disk.

**Reopen if.** Memory warnings or ended content processes become common with 4 pages, or a first open of a mail whose images are on disk needs to be as fast (proposed).
