# 0060. Mail wider than the screen is zoomed out to fit it, and a text part's charset is read from its bytes as well as its label

- **Date:** 2026-12-20
- **Source:** PILLAR-126 (FR-27's set of odd mails); follows [0054](0054-html-mail-blocks-remote-content-with-a-rule-list-and-a-policy.md)

**Context.** FR-27's check is that a set of odd mails renders with no blank body. The set (`ios/Pillar/Mail/OddMail.swift`) turned up two lasting questions. A mail laid out wider than the phone, such as a 900-pixel newsletter table, was cut off at the right: the thread's web view doesn't scroll (0054 sizes it to its content inside the thread's own scroll view), so what is past the edge could never be seen. And Gmail's API undoes a part's transfer encoding but not its charset, while the charset on a part's label is often missing or wrong: UTF-8 labelled ISO-8859-1, Windows-1252 curly quotes labelled ISO-8859-1, or Shift_JIS HTML that names its charset only in its own `<meta>`.

**Choice.**

- A mail wider than its view is zoomed out until its widest content fits: the web view's `pageZoom` is set to the view's width over the content's (`MailWidth`), measured by the app's own script after each load and at each new width, never below a quarter. A zoom is worked out only from a read whose viewport is the view's width: mid-resize, WebKit can lay the content out at the new width before the viewport follows, and that read would shrink a mail that fits. The view's height is the content's height at that zoom. A mail that fits is left at full size. A mail wider than four screens is cut off at the right, as before.
- A text part's bytes are decoded by the first of these that works: UTF-8, when the bytes go past ASCII and are valid UTF-8, whatever the label; the label, with ISO-8859-1, Latin-1 and ASCII read as Windows-1252, as browsers read them (WHATWG Encoding); for HTML, when the part names no charset or its bytes don't decode in the one it names, the charset its own `<meta>` names in its first 1024 bytes (a label that decodes them, even wrongly, wins, as in a browser); then UTF-8, Windows-1252 and Latin-1.

**Reason.** Zooming out is what Apple Mail and Gmail's app do: the whole mail is on screen, and nothing scrolls sideways inside a page that scrolls down. Letting the web view scroll sideways instead nests a horizontal scroll inside the thread's vertical one, and each mail would scroll on its own. Valid UTF-8 beyond ASCII almost never happens by chance in another charset's text, so trusting it over a label fixes the most common wrong label at almost no risk; ISO-2022-JP, the one common charset whose bytes are all ASCII, keeps its label. Windows-1252 for Latin-1 labels is what every browser does, and it differs from Latin-1 only in bytes that are control characters in Latin-1, which mail never means.

**Not chosen.** Sideways scrolling in the web view; CSS that forces tables to the screen's width, which breaks layouts built on fixed widths; trusting the label alone, which shows "RÃ©sumÃ©" for the commonest wrong label; a charset detector that guesses from byte statistics, which is more code than the cases the set turned up need.

**Reopen if.** The thread lets a mail be pinched to zoom, a mail's text is too small to read once fitted, or a mail is found whose label is right but whose bytes are valid UTF-8 by chance.
