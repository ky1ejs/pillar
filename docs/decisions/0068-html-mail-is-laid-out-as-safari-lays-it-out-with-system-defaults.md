# 0068. HTML mail is laid out as Safari lays out the same markup, with the system font and the app's tint where the mail sets none

- **Date:** 2026-12-20
- **Source:** PILLAR-154, from Kyle's device check of TestFlight build 36 against Apple Mail; follows [0054](0054-html-mail-blocks-remote-content-with-a-rule-list-and-a-policy.md), [0060](0060-odd-mail-fits-the-screen-and-decodes-by-its-bytes.md) and [0063](0063-https-images-load-and-likely-tracking-pixels-stay-blocked.md)

**Context.** Pillar showed HTML mail tighter than Apple Mail: paragraphs closer together, less space around the heading and an image, other side padding. The text jumped down when an image arrived, and a mail with no font of its own showed in Times with WebKit's dark-blue links. The app puts its own head in front of every mail (`MailHTML.document`: the policy, the viewport and a `<style>`), and that head changed the layout in four ways, each found on the odd-mail fixtures 17 and 18 beside an ordinary web view loading the same markup:

- A doctype stayed first only when nothing but whitespace came before it. A mail that opens with a comment, a byte order mark or `<?xml?>` before its doctype, which HTML's parser allows, had the head put in front of all of it, so the parser ignored the doctype and laid the mail out in quirks mode. Quirks mode drops the margins WebKit gives a table cell's first and last paragraph and the space under an inline image, and stops tables inheriting font sizes.
- The app's `body{margin:0}` took away WebKit's 8-pixel body margin from every mail that sets none.
- The app's `img{height:auto}` overrode every declared image height. An image with a declared width and height in pixels still kept its box before it loaded, through the aspect ratio WebKit derives from them; one with a percent width (`width="100%" height="200"`) or a height alone was 0 high until it loaded.
- WebKit's defaults for a page that sets none are Times and `#0000ee` links.

A mail's own `<head>` and `<style>` survived the head, and a fluid mail is never zoomed, so neither was a cause.

**Choice.**

- `MailHTML.document` puts the head after the doctype when the markup opens with a byte order mark, whitespace, comments and `<?...>` before it. It reads a comment past only when the comment has no `>` before its closing `-->`, so the early ends `<!-->`, `<!--->` and `--!>` can never hide markup in front of the policy; anything else before the doctype, and the head goes first, as before.
- The app's `<style>` sets no body margin.
- An image's height follows its scaled width only where it declares a width and height that aren't percents; there WebKit holds the box at the declared shape, scaled to fit the page. Otherwise the height the mail declares stays.
- A mail with no font of its own shows in the system font (`font-family: -apple-system` on the root), and a link with no colour of its own shows in the app's tint (`AccentColor` in its light appearance, since a mail's page is always light). Both lose to any rule of the mail's: the font is set on the root, so a font set on the body or anything in it wins, and the link rule and the image rule are inside `:where()`, which has no specificity.
- The height script (`MailHeight.script`) counts the body's bottom margin only for what it adds to the last child's, since the two collapse into one.

Nothing in 0054 or 0063 changes: scripts stay off, and the policy, the rule list and the tracker filter are as they were.

**Reason.** The criterion is the layout Safari gives the sender's markup, and each of the app's own rules either departs from it for a reason (the viewport, fit to width, images no wider than the page) or was a default the app didn't need. The system font and tint are what Apple Mail shows for a mail that leaves them unset, and match the rest of the app.

**Not chosen.** `font: -apple-system-body`, which follows Dynamic Type but also sets a size and line height, so every unstyled mail would be laid out larger than Safari lays it out; Dynamic Type for mail is a change of its own. Stripping everything before the doctype, which loses the mail's comments for no gain. Holding an image's box from an inline style's width and height scaled to the page: CSS can't read the inline values, so such an image keeps its declared height at the page's width.

**What the tests show.** `ios/PillarTests/Mail/MailWebViewTests.swift`: mail 17's paragraphs, heading, footer and content cell are as far apart and as padded as its `<style>` and WebKit's own margins say, and each gap matches an ordinary web view's; mail 18's body keeps 8 pixels; an image held by its part's cache keeps its box, and the text below it and the page's height stay put, for pixel, percent, height-only and inline-style sizes; a mail with no font reads `-apple-system`, Georgia and `<font face>` stay; a plain link reads the tint, a coloured one keeps its colour. `MailHTMLTests` has the doctype cases and the comments that must not be read past.

**Reopen if.** Mail is to follow Dynamic Type, or dark mode restyles mail.
