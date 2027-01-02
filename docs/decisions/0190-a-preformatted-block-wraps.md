# 0190. A preformatted block in HTML mail wraps

- **Date:** 2027-01-01
- **Source:** Kyle, on 2027-01-01, with a screenshot of a GitHub review email whose layout was broken. Adds a default to [0068](0068-html-mail-is-laid-out-as-safari-lays-it-out-with-system-defaults.md).

**Context.** GitHub quotes the lines an inline review comment is on in a `<pre>` that sets only a colour. WebKit doesn't wrap it, so one long line made the page 900 CSS pixels wide, and Pillar zoomed the whole mail to 47% (decision 0060). The other text stayed in a column as wide as the screen at full size, so it was small and filled half the width.

**Choice.** The app's head sets `:where(pre){white-space:pre-wrap}`. Any rule or inline style of the mail's beats it.

**Why.** Reading the mail matters more than laying a `<pre>` out as Safari does.

**Alternatives.** Scrolling the `<pre>` sideways: the mail's web view doesn't scroll, so it needs its own gesture handling beside the thread's.

**Cost.** Columns in a wide preformatted table or diff no longer line up. Other wide content is still zoomed, and its text still doesn't reflow to the zoomed width.

**Reopen if.** A mail that relies on preformatted columns reads badly.
