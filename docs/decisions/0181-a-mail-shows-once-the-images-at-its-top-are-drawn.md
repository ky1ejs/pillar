# 0181. A mail shows once the images at its top are drawn, or after 100 ms

- **Date:** 2026-12-29
- **Source:** Kyle's report on 2026-12-28, with a recording of a newsletter opened in dark mode, and his yes on 2026-12-29 to a short, capped wait; follows [0162](0162-the-pages-of-the-mails-read-last-are-kept-loaded.md).
- **Changes:** 0162 turned down holding a mail back until its cached images are drawn, and left the first open as it was. This record holds it back, for a short time only. The rest of 0162 is unchanged.

**Context.** A mail showed as soon as its markup was measured, before its images. A newsletter is often white boxes that hold nothing but images, so in a dark thread it flashed white, for one frame (about 17 ms) on each of the recording's four opens. 0162 removes that for a mail opened again, not for a first open, one after a relaunch, or one after 4 others.

**Choice.** `MailWebPage` reports `onReady` once for each load, and `MailWebView` shows the mail and its footer then, not at the first height. Until then the thread's own background shows. From the first measurement, the page:

1. waits until every visible `<img>` that starts within the first screen can be drawn or has failed (`HTMLImageElement.decode()`);
2. measures the mail again, since those images can change its height;
3. waits until WebKit has drawn a frame at that height. The view is 28 points tall until it is measured, so nothing below that has been drawn before.

The whole wait ends after 100 ms (`MailOpening.imageWait`), whatever is missing.

**What it costs.** On an iPhone 18 Pro simulator, a mail of five 1200 by 1800 JPEGs in the disk cache was ready 35 to 50 ms after its first measurement, in 10 opens, with no white frame. Not measured on a phone.

**Limits.** A mail whose first images must be downloaded, or take longer than 100 ms, still shows its background first, and shows up to 100 ms later than before. CSS background images aren't waited for. A mail that is white itself still shows white.

**Alternatives.**

- Wait with no limit: a slow or dead image host would hide the mail's text.
- Give the web view a dark background: the white is the mail's own, and a mail's colours assume a light page.

**Reopen if.** The flash still shows on a phone for mail whose images are on disk (proposed).
