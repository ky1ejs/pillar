import Foundation

/// How tall a mail's web view is, and when to measure it again.
///
/// The height is the bottom of the mail's own content, measured by the app's script at the end of the body, not the
/// scroll view's content size. WebKit's content is never shorter than the view, so following the content size feeds
/// the view's height back into itself: a `100vh` element, or a `height="100%"` table in a mail with no doctype, grows
/// the view without end, and a taller view never shrinks when it gets wider.
public enum MailHeight {
    /// The tallest a mail's view gets, so a mail that still depends on the view's height can't grow without end.
    static let maximum: CGFloat = 40_000

    /// The app's script, run in its own world: adds a 1-point marker at the end of the body (1 point, so no margin
    /// collapses past it), and returns the lowest bottom of the marker and the body's children, counting what a
    /// child scrolls, plus what the body has below: its bottom padding and border, and its bottom margin less the
    /// last child's, which the two share when nothing comes between them (a body keeps WebKit's 8-pixel margin,
    /// decision 0068). It keeps nothing, and reaches the DOM through the prototypes, so a mail's `id` or `name` can't
    /// stand in for anything it uses. Content JavaScript being off doesn't stop it.
    public static let script = """
        (() => {
          const body = Reflect.get(Document.prototype, 'body', document);
          if (!body) { return 0; }
          const box = (node) => Element.prototype.getBoundingClientRect.call(node);
          const end = Document.prototype.createElement.call(document, 'div');
          end.style.cssText = 'display:block!important;clear:both!important;height:1px!important;'
            + 'margin:0!important;padding:0!important;border:0!important;position:static!important;'
            + 'float:none!important;overflow:hidden!important';
          body.appendChild(end);
          let bottom = box(end).bottom;
          // The node before the marker, past whitespace and comments. Only a block's bottom margin can collapse with
          // the body's: after text or an inline element, the gap above the marker is the line itself.
          let previous = Reflect.get(Node.prototype, 'previousSibling', end);
          // An element that makes no box in the flow (`display:none`, such as a `<style>`, floated or positioned)
          // ends no collapse, so it is passed over too.
          const passed = (node) => {
            const type = Reflect.get(Node.prototype, 'nodeType', node);
            if (type === 8) { return true; }
            if (type === 3) { return !/\\S/.test(Reflect.get(CharacterData.prototype, 'data', node)); }
            if (type !== 1) { return false; }
            const style = getComputedStyle(node);
            return style.display === 'none' || style.float !== 'none' || ['absolute', 'fixed'].includes(style.position);
          };
          while (previous && passed(previous)) {
            previous = Reflect.get(Node.prototype, 'previousSibling', previous);
          }
          const flow = previous && Reflect.get(Node.prototype, 'nodeType', previous) === 1
            ? getComputedStyle(previous) : null;
          const block = flow && !flow.display.startsWith('inline') && !['none', 'contents'].includes(flow.display)
            && flow.float === 'none' && !['absolute', 'fixed'].includes(flow.position);
          const above = block ? Math.max(0, box(end).top - box(previous).bottom) : 0;
          for (const child of body.children) {
            const scrolled = box(child).top + Reflect.get(Element.prototype, 'scrollHeight', child);
            bottom = Math.max(bottom, box(child).bottom, scrolled);
          }
          end.remove();
          const style = getComputedStyle(body);
          const padding = ['paddingBottom', 'borderBottomWidth']
            .reduce((sum, key) => sum + (parseFloat(style[key]) || 0), 0);
          let margin = parseFloat(style.marginBottom) || 0;
          // With nothing under the body's content, its bottom margin and its last child's collapse into one, which
          // the marker holds apart: the child's lies above the marker, so count only what the body's adds to it.
          if (padding === 0) { margin = Math.max(0, margin - above); }
          return bottom + window.scrollY + padding + margin;
        })()
        """

    /// The name of the message the app's own script posts once the mail's markup is parsed, before its images have
    /// loaded, so the mail's text is measured and shown while an inline image is still being fetched.
    public static let parsedMessage = "pillarParsed"

    /// That script, run at the end of the document in the app's own world, which the mail can't reach.
    public static let parsedScript = "window.webkit.messageHandlers.\(parsedMessage).postMessage(0)"

    /// The view's height for a measured content height: whole points, at least 1, at most `maximum`.
    public static func height(measured: Double) -> CGFloat {
        guard measured.isFinite else { return 1 }
        return min(max(CGFloat(measured.rounded(.up)), 1), maximum)
    }

    /// Whether a change in the page's content calls for measuring again: only once the view's width differs from
    /// the width of the last measurement. A change at the same width is what setting the height itself causes.
    public static func measuresAgain(measuredAt width: CGFloat?, width now: CGFloat) -> Bool {
        guard let width else { return false }
        return abs(width - now) >= 0.5
    }
}
