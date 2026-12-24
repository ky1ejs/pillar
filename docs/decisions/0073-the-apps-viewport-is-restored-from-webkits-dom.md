# 0073. The app's viewport is restored from WebKit's DOM after parsing

- **Date:** 2026-12-24
- **Source:** PILLAR-157, split from PILLAR-153 by PILLAR-156; Kyle's answer B on PILLAR-D58, WebKit's own DOM is the source of truth.
- **Supersedes:** 0060's choice to take a mail's viewport tags out before load. Its fit-to-width and charset choices stand.

**Context.** The Swift viewport strip read markup differently from WebKit. A commented-out `<meta` with an unclosed quote, combining marks beside delimiters, and the form and formatting-element shapes from PR 125's review 6431561890 could leave a mail's fixed-width viewport in force. Teaching a second parser more HTML rules repeats the problem that 0069 removed for images.

**Choice.** The mail's markup is loaded unchanged, behind the app's head and with its doctype kept first as before. `MailHTML.withoutViewport` and its regular expression are deleted. At document end, a user script in the app's `.defaultClient` content world removes viewport meta elements from WebKit's parsed DOM, then appends a new `width=device-width, initial-scale=1` meta element to the head. It runs before the remote-image check, the held-image styles, and the parsed message that starts the first measurement. The script reaches the head, elements, attributes, parents and mutations through DOM prototypes, so mail's named elements cannot replace them. Mail's JavaScript stays disabled.

**Reason.** WebKit processes a newly appended viewport after parsing, allowing the app to restore its viewport without interpreting or rewriting mail markup in Swift. A viewport at the end of a long document has already been parsed when the script runs. The existing zoom and height code can therefore work from the same view-width layout viewport it expects.

**Verification.** FR-27's `theParsedMailsViewportIsRestored` loads real `MailWebPage` instances and checks `MailWidth.script`'s layout viewport at zoom 1 against the 390-point view: a fixed-width viewport in the head and body, the comment and combining-mark cases, the review's form and two formatting-element shapes, a viewport after 4,000 paragraphs, and named elements that collide with the DOM operations. It also checks that the DOM has just the app's viewport. `aMailWithItsOwnViewportFitsAndSettles` keeps its existing narrow, wide and initial-scale checks; the other fit-to-width and height tests remain.

**Not chosen.** Keeping a Swift strip, adding an HTML parser, serialising the DOM and loading it again, or changing the fit-to-width calculation.

**Reopen if.** WebKit stops applying viewport changes after parsing, or a parsed mail leaves the layout viewport different from the view at zoom 1.
