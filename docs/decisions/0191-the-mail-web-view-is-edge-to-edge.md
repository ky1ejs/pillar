# 0191. The mail web view is edge to edge, and the side margin belongs to the page

- **Date:** 2027-01-01
- **Source:** Kyle, on 2027-01-01, after zooming into a mail and seeing the web view's edges. Supersedes the body margin in [0068](0068-html-mail-is-laid-out-as-safari-lays-it-out-with-system-defaults.md) at the sides.

**Context.** The thread padded the web view by 16 points, inside which the page had WebKit's 8-pixel body margin. A pinch zoom cut the mail off at the padding, and a mail couldn't reach the screen's edges.

**Choice.** The web view spans the screen's width, with no rounded corners. The app's head sets `:where(body){margin-left:16px;margin-right:16px}`, which any margin a mail sets on its body beats. The header, attachments, actions and plain text keep their padding.

**Why.** Other mail apps show mail edge to edge, and the mail's CSS should decide its margin.

**Alternatives.** WebKit's 8 pixels alone: text would start 8 points left of the sender's avatar.

**Cost.** A mail that sets no body margin no longer matches Safari at the sides.

**Reopen if.** Mail that sets no margin reads badly.
