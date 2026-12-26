# 0121. A mail made for the device's width has its too-wide boxes capped before any zoom

- **Date:** 2026-12-26
- **Source:** PILLAR-251, Kyle's report that newsletters made for phones don't render well; extends [0060](0060-odd-mail-fits-the-screen-and-decodes-by-its-bytes.md) and [0073](0073-the-apps-viewport-is-restored-from-webkits-dom.md)

**Context.** A newsletter with `width=device-width` in its viewport and rules for phones and for wide screens showed in Pillar with its layout for wide screens, in small text. Its outer `<div>` has an inline width of 650 pixels. The fit to width (0060) zoomed the page out to fit 650 pixels, and `pageZoom` widens the layout viewport by the same factor. The mail's `min-width: 525px` rules then applied on a phone. Apple Mail shows the same mail at full size with its layout for phones.

**Choice.** Before the first zoom, at full size, the app's script (`MailWidth.capScript`) caps the mail's too-wide boxes:

- Only in a mail whose own last viewport asks for `width=device-width`. The viewport script (0073) notes that before it removes the mail's viewports.
- Only a block, flex, grid or inline-block box in the flow that passes the page's right edge and is wider than the room its parent has. It gets a `max-width` of that room, as an inline `!important` rule. Tables, images and positioned boxes are never capped.
- All or nothing. Every cap is undone, and the mail is zoomed out as 0060 says, if the mail still doesn't fit or the caps cost it anything: any box in it is further past the page's left edge than before, or its content overflows it more, sideways or down. Such content would be cut off or drawn over what comes next.
- Afresh at each measurement. A mail is measured when it is parsed, when its images have loaded and at each new width. Each time, the earlier caps are undone first, so the outcome depends only on the mail as it is then.

**Reason.** A sender who asks for the device's width says the mail is laid out for it, so a wider box is a mistake or a fallback for another mail app, and its text can wrap. Undoing caps that don't help keeps 0060's reason not to force widths: a layout built on fixed widths is shown as its sender made it.

**Not chosen.** Capping every mail: one that never says it is made for phones may depend on its fixed widths. Capping tables: 0060 rejected it. Keeping the layout viewport at the view's width while zooming: it would keep the layout for phones, but still in text too small to read.

**Limits.** Any other mail made for phones that is too wide is still zoomed out, and can still get its rules for wide screens. Examples: a fixed-width table wider than the screen; a too-wide box inside a table cell, even in a table of `width="100%"`, since the cell grows to hold it; a fixed width on the `body`; a `min-width`; a box with a fixed height its wrapped text outgrows; and more than 100 boxes to cap.

**Reopen if.** Such a mail turns up, or a capped mail reads worse than it would zoomed out.
