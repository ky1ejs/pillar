# 0054. HTML mail renders in a web view with scripts off, and remote content is blocked by both a content rule list and a content security policy

- **Date:** 2026-12-19
- **Source:** PILLAR-121 (goal PILLAR-117, M4), whose acceptance criteria ask for this record. FOUNDING.md's FR-25 and FR-26. Kyle's answer A to PILLAR-D44 (remote content loads on a tap, for that one message, and nothing is remembered) shapes the seam left for PILLAR-122; this record does not build the tap.

**Context.** `ThreadView` showed HTML mail as text made from the markup (`MessageText.plainText(fromHTML:)`), so nothing in it could load or run. FR-25 asks for HTML in a `WKWebView` with remote content blocked until a tap, and FR-26 for scripts that never run. A mail's markup is written by its sender. A remote image is how a sender learns that, when and where a mail was opened, and a stylesheet, font, frame, `<link>` prefetch or media element tells it the same. `WKWebView` offers three locks: content JavaScript can be turned off (`WKWebpagePreferences.allowsContentJavaScript`), a compiled content rule list (`WKContentRuleList`) blocks loads by URL before they start, and a content security policy in the document limits what the page may load.

**Choice.** Both network locks, and JavaScript off.

- `MailWebPage` (`ios/Pillar/Mail/MailWebView.swift`) makes the web view: content JavaScript off, windows never opened by script, a non-persistent data store, no data detectors, and media that never plays without a tap.
- A content rule list blocks every load whose URL has an authority, `^[a-z0-9+.-]+://`: http, https, ws, wss, ftp and file. The mail itself loads as `about:blank` (`loadHTMLString(_:baseURL: nil)`), and `data:` URLs have no authority, so both still load. The list is compiled once per launch, and a mail is never loaded before it is in place. If it can't be compiled, the thread shows the mail as text (`plainText(fromHTML:)`), as before.
- `MailHTML.document` puts a `<meta http-equiv="Content-Security-Policy">` in front of the mail's markup, after a doctype if there is one: `default-src 'none'; style-src 'unsafe-inline'; img-src data:; font-src data:; media-src data:; form-action 'none'; base-uri 'none'`. Being first, it is in force before any of the mail is parsed. A second policy in the mail can only narrow it. It also turns DNS prefetch off.
- `MailNavigation.decide` lets only the first load of the mail's own document through. A tapped http or https link opens in the system browser. Every other navigation is cancelled: other links (`mailto:` until compose exists, `javascript:`), frames, form posts and refreshes.
- The page is light (`color-scheme: light`, a white web view) in dark mode too, since a mail's own colours mostly assume a light page. Restyling mail for dark mode is out of PILLAR-121's scope.
- The web view is as tall as its content, and never scrolls itself, so the thread's scroll view scrolls the mail. `MailHeight` measures the bottom of the mail's own content with the app's script, which runs in the app's own content world (content JavaScript being off doesn't stop it, and the page's policy doesn't apply to it), once the page loads and again only when the view's width changes. It doesn't follow the scroll view's `contentSize`: that is never less than the view, so feeding it back into the view's height grows a mail laid out by the view's height (a `100vh` element, a `height="100%"` table with no doctype) without end, and never shrinks a view that gets wider. The height is capped at 40,000 points.
- If iOS ends WebKit's content process, `MailWebPage` loads the mail again, rule list first, up to three times between finished loads.

**Reason.** The tests show the two together block every load they try; neither was tested alone. Each covers a gap the other leaves:

- The rule list is outside the document. Nothing in the mail can change it, and it blocks by URL whatever kind of load it is, including kinds a policy may not govern, such as a `<link rel="prefetch">`, which content security policy left to the deprecated `prefetch-src`.
- The policy blocks by kind, not by URL, so a scheme the rule list's pattern misses is still refused. It holds if the rule list is ever loosened for one message, so a mail loaded with remote images on (PILLAR-122) still runs no script and posts no form.
- JavaScript off is FR-26 itself, and the policy's `default-src 'none'` refuses script a second time.

The cost is small. Compiling a one-rule list takes milliseconds, once per launch.

**What the tests show.** `ios/PillarTests/Mail/MailWebViewTests.swift`: a listener in the test process serves a pixel, and a fixture asks for it over http and https from an `<img>`, `srcset`, `<picture>`, a CSS `url()` and `@import`, a `@font-face`, a stylesheet `<link>`, a `<link rel="prefetch">`, `preload` and `icon`, a table background, an `<iframe>`, `<audio>`, a video poster, an `<object>` and a meta refresh. The listener sees no connection from `MailWebPage`. An ordinary web view loading the same markup does reach it, so the listener can see a web view's requests. A fixture's `<script>`, `onload`, `onerror` and `javascript:` link change neither the title nor the page. The navigation rule has its own unit tests. A `100vh` mail and a no-doctype `height="100%"` table settle at one height with the height fed back into the view's frame, a view that gets wider gets shorter, and a mail whose content process is ended loads again with the listener still seeing no connection. The UI tests open the fake Gmail's HTML newsletter online and offline from a kept store (FR-34).

**Limits.**

- A mail laid out wider than the screen, such as a 600-pixel table, is cut off at the right: the web view doesn't scroll sideways and doesn't scale the mail down. PILLAR-126's odd-mail fixtures are where that gets handled.
- `cid:` images (PILLAR-124) have no authority, so the rule list doesn't block them, but the policy's `img-src data:` does. PILLAR-124 adds `cid:` to `img-src` with its scheme handler.
- What WebKit does before a load is decided, such as speculative DNS for a link, wasn't observed: the tests count connections, not lookups. DNS prefetch is turned off in the document.

**Alternatives.** A content security policy alone: rejected, since it lives inside the mail's document, and may not cover prefetch. A content rule list alone: rejected, since it blocks by URL pattern only and leaves script to the JavaScript switch alone. Keeping the text view for HTML: rejected by FR-25. A custom URL scheme handler that answers every request: rejected, since WebKit doesn't let an app take over `http` or `https`.

**Seam for PILLAR-122.** Loading remote content for one message means loading that message again in its own `MailWebPage` without the rule list and with a policy whose `img-src`, `style-src` and `font-src` allow `https:`, keeping `script-src`, `frame-src` and `form-action` at none and JavaScript off. Nothing is remembered: a new `MailWebPage` starts blocked.

**Reopen if.** WebKit lets a policy be set from outside the document (a response header for `loadHTMLString`), a mail is found that makes a request past both locks, or Kyle wants mail to follow dark mode.
