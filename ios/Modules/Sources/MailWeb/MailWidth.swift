import Foundation

/// How a mail wider than its view is fitted to it (decision 0060): the page is zoomed out, as a browser's zoom
/// does, until the mail's widest content is as wide as the view, so nothing is off screen and the page never
/// scrolls sideways. The view's scroll view doesn't scroll, so content past the right edge could never be seen.
///
/// Zooming out widens the layout viewport, which turns on a mail's rules for wide screens. So a mail that says it is
/// made for the device's width first has its too-wide boxes capped (`capScript`, decision 0121), and is zoomed only
/// if it still doesn't fit.
public enum MailWidth {
    /// The furthest a mail is zoomed out: a quarter of its size. A mail wider than four screens is cut off at the
    /// right rather than shown too small to read.
    static let minimumZoom: CGFloat = 0.25

    /// The app's script, run in its own world: the page's content width and its layout viewport's width, in CSS
    /// pixels, and how many boxes `capScript` has capped, as `[content, viewport, capped]`.
    public static let script = """
        (() => {
          const root = Reflect.get(Document.prototype, 'documentElement', document);
          if (!root) { return [0, 0, 0]; }
          const capped = window[Symbol.for('\(capsNote)')] || [];
          return [Reflect.get(Element.prototype, 'scrollWidth', root), window.innerWidth, capped.length];
        })()
        """

    /// The symbol `capScript` keeps the boxes it has capped under, each with its sender's `style`.
    private static let capsNote = "pillar.caps"

    /// The app's script, run in its own world at full size: in a mail whose own viewport asks for the device's width,
    /// caps each block that is wider than the block it is in, and past the page's right edge, to that block's width.
    /// It starts from the sender's own layout, with the caps of an earlier measurement undone, since images that have
    /// loaded since can change what fits. Every cap is undone, so the zoom works on the sender's own layout, if the
    /// mail still doesn't fit, or if the caps cost it anything: a box of any kind that is now further past the page's
    /// left edge, which no scroll width counts, or whose content now overflows it more, sideways or down, where it
    /// would be clipped or drawn over what comes next.
    ///
    /// Tables, images and positioned boxes are never capped. A parent comes before its children, so a box that was
    /// only as wide as its parent has already shrunk with it. Each cap makes WebKit lay the page out again, so there
    /// are at most 100.
    public static let capScript = """
        (() => {
          if (window[Symbol.for('\(MailHTML.deviceWidthNote)')] !== true) { return; }
          const root = Reflect.get(Document.prototype, 'documentElement', document);
          const body = Reflect.get(Document.prototype, 'body', document);
          if (!root || !body) { return; }
          const caps = Symbol.for('\(capsNote)');
          const undo = () => {
            for (const [node, style] of window[caps] || []) {
              if (style === null) {
                Element.prototype.removeAttribute.call(node, 'style');
              } else {
                Element.prototype.setAttribute.call(node, 'style', style);
              }
            }
            window[caps] = [];
          };
          undo();
          const size = (node, key) => Reflect.get(Element.prototype, key, node);
          const fits = () => size(root, 'scrollWidth') <= window.innerWidth + 0.5;
          if (fits()) { return; }
          const nodes = [body, ...Element.prototype.querySelectorAll.call(body, '*')]
            .filter((node) => node instanceof HTMLElement);
          // How far each box is past the left edge, and how much its content overflows it, sideways and down. A box
          // with no size has no overflow to compare: an inline element, or a hidden preheader.
          const overflow = (node) => {
            const past = Math.max(0, -Element.prototype.getBoundingClientRect.call(node).left);
            const [across, down] = [size(node, 'clientWidth'), size(node, 'clientHeight')];
            return across > 0 && down > 0
              ? [past, size(node, 'scrollWidth') - across, size(node, 'scrollHeight') - down] : [past, 0, 0];
          };
          const before = nodes.map(overflow);
          const sum = (style, keys) => keys.reduce((total, key) => total + (parseFloat(style[key]) || 0), 0);
          const displays = ['block', 'flow-root', 'flex', 'grid', 'inline-block', 'inline-flex', 'inline-grid'];
          const replaced = ['IMG', 'VIDEO', 'AUDIO', 'CANVAS', 'OBJECT', 'EMBED', 'IFRAME', 'INPUT'];
          for (const node of nodes) {
            if (node === body) { continue; }
            const box = Element.prototype.getBoundingClientRect.call(node);
            if (box.right <= window.innerWidth + 0.5) { continue; }
            if (replaced.includes(Reflect.get(Element.prototype, 'tagName', node))) { continue; }
            const style = getComputedStyle(node);
            if (!displays.includes(style.display) || !['static', 'relative'].includes(style.position)) { continue; }
            const parent = Reflect.get(Node.prototype, 'parentElement', node);
            const room = size(parent, 'clientWidth') - sum(getComputedStyle(parent), ['paddingLeft', 'paddingRight']);
            // WebKit gives the right margin of a box wider than its parent as the negative that evens it out.
            const margins = ['marginLeft', 'marginRight']
              .reduce((total, key) => total + Math.max(0, parseFloat(style[key]) || 0), 0);
            if (box.width + margins <= room + 0.5) { continue; }
            if (window[caps].length === 100) { break; }
            // What a `max-width` leaves out, so the whole box fits, margins and all.
            const outside = margins + (style.boxSizing === 'border-box' ? 0
              : sum(style, ['paddingLeft', 'paddingRight', 'borderLeftWidth', 'borderRightWidth']));
            window[caps].push([node, Element.prototype.getAttribute.call(node, 'style')]);
            Reflect.get(HTMLElement.prototype, 'style', node)
              .setProperty('max-width', 'calc(100% - ' + outside + 'px)', 'important');
          }
          const costs = () => nodes.some((node, index) =>
            overflow(node).some((amount, side) => amount > before[index][side] + 1));
          if (!fits() || costs()) { undo(); }
        })()
        """

    /// The zoom that fits content `content` CSS pixels wide into a viewport `viewport` CSS pixels wide, laid out at
    /// `zoom`: `zoom` itself when it fits already, or a smaller one that fits it, but never below `minimumZoom`.
    public static func zoom(content: Double, viewport: Double, at zoom: CGFloat) -> CGFloat {
        guard content.isFinite, viewport.isFinite, viewport > 0, content > viewport + 0.5 else { return zoom }
        return max(minimumZoom, zoom * CGFloat(viewport / content))
    }

    /// Whether a layout viewport `viewport` CSS pixels wide, at `zoom`, is the view's `width` in points. While the
    /// view is resized, WebKit can lay the content out at the new width before the viewport catches up, and a zoom
    /// worked out from that read would shrink a mail that fits.
    public static func viewportMatches(_ viewport: Double, at zoom: CGFloat, width: CGFloat) -> Bool {
        viewport.isFinite && abs(CGFloat(viewport) * zoom - width) < 1
    }
}
