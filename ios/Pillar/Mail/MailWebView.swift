import CryptoKit
import PillarStore
import PillarSync
import SwiftUI
import WebKit
// Only the iPhone app builds this file. A macOS test target, PillarMacMailTests, builds it too, to run MailWebPageTests
// without a simulator (PILLAR-379): what differs is in `#if os(macOS)`, and the iPhone's code is unchanged.
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// A message's HTML as the web view loads it, and the locks on what it may load (decisions 0054, 0063 and 0069).
///
/// FR-25: a mail's remote images load over https when it opens, with no tap, except likely tracking pixels, and
/// nothing else in a mail makes a request. Nothing remote loads in the web view itself: a content rule list blocks
/// every load with a `scheme://` URL (http, https, ws, ftp, file), and a content security policy put in front of the
/// mail allows inline styles, `data:` URLs, and images from `cid:` and the app's `pillar-image:` scheme only. Once
/// WebKit has parsed the mail, the app's check (`RemoteImages`) reads WebKit's own DOM, and points each image that
/// isn't a likely tracking pixel at `pillar-image:`, which the app fetches (`RemoteImageSchemeHandler`). FR-26:
/// content JavaScript is off for the web view, and the policy allows no script either. FR-27: inline images load
/// from `cid:` URLs, which the app answers from the message's own parts (`MailImageSchemeHandler`), never from the
/// network.
enum MailHTML {
    /// The policy every mail is loaded under, the same for every mail: no script, no frame, no form, no base URL,
    /// and nothing remote. Images may come from `cid:`, the message's own parts, and `pillar-image:`, the remote
    /// images the check approved.
    static let contentSecurityPolicy = [
        "default-src 'none'", "style-src 'unsafe-inline'", "img-src data: cid: \(RemoteImages.scheme):",
        "font-src data:", "media-src data:", "form-action 'none'", "base-uri 'none'",
    ].joined(separator: "; ")

    /// The content rule list, in WebKit's JSON: block every load whose URL has an authority (`scheme://`). The mail
    /// itself is `about:blank`, and `data:`, `cid:` and `pillar-image:` URLs have no authority, so they still load.
    static let rules = #"[{"trigger":{"url-filter":"^[a-z0-9+.-]+://"},"action":{"type":"block"}}]"#

    /// What goes in front of a mail's own markup: the policy, no referrer, no DNS prefetch, a page as wide as the
    /// screen, light colours (the mail's own colours assume a light page), images no wider than the page, and the
    /// defaults for a mail that sets none (decision 0068): the system font and the app's tint for links. The mail's
    /// own rules beat each default: the font is set on the root, so a font the mail sets on its body or anything in
    /// it wins, and the link colour and an image's scaled height sit in `:where()`, which counts for nothing against
    /// any selector of the mail's.
    ///
    /// The web view spans the screen, so the side margin is the page's: 16 pixels, as the header above it has, which
    /// a mail's own `body` margin replaces (decision 0191).
    ///
    /// A link takes the tint only in a body with no `link` attribute: WebKit applies `<body link>` as its own
    /// default link colour, which any rule of the app's would beat.
    ///
    /// A `<pre>` wraps unless the mail says otherwise (decision 0190): a long quoted line would zoom the whole mail
    /// out.
    ///
    /// An image's height follows its scaled width (`height:auto`) only where it declares a width and height that
    /// aren't percents; `heldImages` pins that box to the declared shape. An image with a percent keeps the height it
    /// declared, so the text below it doesn't move when it arrives.
    private static let head = """
        <meta http-equiv="Content-Security-Policy" content="\(contentSecurityPolicy)">\
        <meta name="referrer" content="no-referrer">\
        <meta http-equiv="x-dns-prefetch-control" content="off">\
        <meta name="viewport" content="width=device-width, initial-scale=1">\
        <meta name="color-scheme" content="light">\
        <style>html{-webkit-text-size-adjust:100%;font-family:-apple-system}body{overflow-wrap:break-word}\
        :where(body){margin-left:16px;margin-right:16px}\
        :where(body:not([link]) a:link){color:\(linkColor)}:where(pre){white-space:pre-wrap}img{max-width:100%}\
        :where(img[width][height]:not([width$="%"]):not([height$="%"])){height:auto}</style>
        """

    /// The app's script, run in its own world once the mail's markup is parsed, which holds each image's declared box
    /// whether or not the image has loaded (decision 0068). A width and height in pixels, each from the image's
    /// inline style or its attributes in any mix, become its `aspect-ratio`, with no `auto`, so the image's real shape
    /// can't replace the declared one when it loads; the declared height gives way to `height:auto`, unless a rule
    /// of the mail's sets another, so the box keeps that shape when it is scaled down to the page. The image fills
    /// its box, as Safari draws it. An image that declares a height but no width, and gets none from the mail's
    /// rules, is drawn at its own shape inside its box (`object-fit:contain`), since the page's width caps the box's
    /// width. A mail's own `aspect-ratio` or `object-fit` stays. It reaches the DOM through the
    /// prototypes, so a mail's `id` or `name` can't stand in for anything it uses.
    static let heldImages = """
        (() => {
          const images = Array.from(Reflect.get(Document.prototype, 'images', document));
          if (!images.length) { return; }
          const attribute = (node, name) => Element.prototype.getAttribute.call(node, name);
          const pixels = (value) => {
            const match = /^\\s*(\\d+(?:\\.\\d+)?)(?:px)?\\s*$/i.exec(value || '');
            const number = match ? parseFloat(match[1]) : 0;
            return number > 0 ? number : null;
          };
          // Whether no rule of the mail's sets the image's width: a width attribute, which every rule beats, stays.
          const autoWidth = (image) => {
            Element.prototype.setAttribute.call(image, 'width', '1');
            const auto = getComputedStyle(image).width === '1px';
            Element.prototype.removeAttribute.call(image, 'width');
            return auto;
          };
          // Only plain, explicitly sized images in the body flow share a measurement pass. A nested
          // image can depend on a table or another containing block whose size changes after a write.
          // Inline styles or sender layout rules can also make an earlier write change the next box.
          const canBatch = () => {
            const body = Reflect.get(Document.prototype, 'body', document);
            if (Document.prototype.querySelector.call(document, '[style]')) { return false; }
            // With no inline styles, images without a height attribute get no writes, including the load hold.
            if (!images.filter(image => attribute(image, 'height') !== null).every(image =>
              Reflect.get(Node.prototype, 'parentNode', image) === body
              && attribute(image, 'align') === null && attribute(image, 'hidden') === null
              && /^[1-9][0-9]*$/.test(attribute(image, 'width'))
              && /^[1-9][0-9]*$/.test(attribute(image, 'height'))
            )) { return false; }
            // A write can change selector matches (img[style] + img). Allow only paint declarations.
            // Skip the app's own first sheet.
            const sheets = Reflect.get(Document.prototype, 'styleSheets', document);
            const paint = new Set([
              'color', 'background-image', 'background-color', 'background-position', 'background-size',
              'background-repeat', 'background-attachment', 'background-origin', 'background-clip',
            ]);
            for (let i = 1; i < sheets.length; i++) {
              let rules;
              try { rules = sheets.item(i).cssRules; } catch (error) { return false; }
              for (const rule of Array.from(rules)) {
                if (!(rule instanceof CSSStyleRule) || rule.cssRules?.length
                    || !Array.from(rule.style).every(property => paint.has(property))) { return false; }
              }
            }
            return true;
          };
          const batch = canBatch();
          const apply = [];
          const write = (change) => {
            if (batch) { apply.push(change); } else { change(); }
          };
          for (const image of images) {
            const style = Reflect.get(HTMLElement.prototype, 'style', image);
            const computed = getComputedStyle(image);
            const inlineHeight = style.getPropertyValue('height');
            const width = pixels(style.getPropertyValue('width')) ?? pixels(attribute(image, 'width'));
            const height = pixels(inlineHeight) ?? pixels(attribute(image, 'height'));
            if (width && height) {
              if (inlineHeight && !pixels(inlineHeight) && inlineHeight !== 'auto') { continue; }
              if (!computed.aspectRatio.startsWith('auto')) { continue; }
              // Still the declared height, so no rule of the mail's sets another: it gives way to the ratio.
              const declared = Math.abs(parseFloat(computed.height) - height) < 0.5;
              write(() => {
                style.setProperty('aspect-ratio', width + ' / ' + height);
                if (declared) { style.setProperty('height', 'auto'); }
              });
            } else if (height && !style.getPropertyValue('width') && attribute(image, 'width') === null
                       && computed.objectFit === 'fill' && autoWidth(image)) {
              write(() => style.setProperty('object-fit', 'contain'));
            }
          }
          for (const change of apply) { change(); }
        })()
        """

    /// The app's tint (`AccentColor`) as CSS, in its light appearance: a mail's page is always light.
    static let linkColor: String = {
        #if os(macOS)
        var tint = NSColor.systemBlue
        NSAppearance(named: .aqua)?.performAsCurrentDrawingAppearance {
            tint = (NSColor(named: "AccentColor") ?? .systemBlue).usingColorSpace(.sRGB) ?? .systemBlue
        }
        #else
        let tint = (UIColor(named: "AccentColor") ?? .systemBlue)
            .resolvedColor(with: UITraitCollection(userInterfaceStyle: .light))
        #endif
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        tint.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        let byte = { (value: CGFloat) in Int((min(max(value, 0), 1) * 255).rounded()) }
        return String(format: "#%02x%02x%02x", byte(red), byte(green), byte(blue))
    }()

    /// Restores the app's viewport after WebKit has parsed the whole mail, before any measurement (decision 0073).
    /// WebKit processes a newly appended viewport even after a mail's own viewport has set its layout width.
    /// Read only WebKit's DOM, through prototypes so named elements cannot replace the operations we use.
    ///
    /// It first notes whether the mail's own viewport, the last one after the app's in `head`, asks for the device's
    /// width: such a mail says it lays itself out for a phone, which `MailWidth.capScript` reads (decision 0121).
    /// The note is under a symbol in the app's own world, so nothing in the mail can set it.
    static let viewport = """
        (() => {
          const deviceWidth = Symbol.for('\(deviceWidthNote)');
          window[deviceWidth] = false;
          const head = Reflect.get(Document.prototype, 'head', document);
          if (!head) { return; }
          const metas = Document.prototype.getElementsByTagName.call(document, 'meta');
          let viewports = 0;
          for (const meta of Array.from(metas)) {
            const name = Element.prototype.getAttribute.call(meta, 'name');
            if ((name || '').trim().toLowerCase() !== 'viewport') { continue; }
            viewports += 1;
            if (viewports > 1) {
              const content = Element.prototype.getAttribute.call(meta, 'content') || '';
              window[deviceWidth] = /(^|[\\s,;])width\\s*=\\s*device-width/i.test(content);
            }
            const parent = Reflect.get(Node.prototype, 'parentNode', meta);
            Node.prototype.removeChild.call(parent, meta);
          }
          const viewport = Document.prototype.createElement.call(document, 'meta');
          Element.prototype.setAttribute.call(viewport, 'name', 'viewport');
          Element.prototype.setAttribute.call(viewport, 'content', 'width=device-width, initial-scale=1');
          Node.prototype.appendChild.call(head, viewport);
        })()
        """

    /// The symbol `viewport` keeps its note under.
    static let deviceWidthNote = "pillar.deviceWidth"

    /// The mail's markup as it is, with `head` first so the policy precedes the mail. A doctype stays first,
    /// also behind a byte order mark or comments (`prolog`), so the mail keeps the mode it asked for.
    /// The app's viewport is restored from WebKit's DOM after parsing, rather than stripping markup in Swift.
    static func document(_ html: String) -> String {
        guard let prolog = prolog(html) else { return head + html }
        let scalars = html.unicodeScalars
        return String(scalars[prolog]) + head + String(scalars[prolog.upperBound...])
    }

    /// The mail's comments and doctype, when its markup opens with a doctype behind nothing but what HTML's parser
    /// lets stand before one: a byte order mark at the very start, HTML's whitespace, comments, and `<?...>`, which
    /// the parser reads as a comment. The byte order mark and the whitespace before the first of them are left out.
    /// Anything else before a doctype makes the parser ignore it and lay the page out in quirks mode, so `head`
    /// must come after the doctype, never before it. Nil when the markup doesn't open that way: then `head` goes
    /// first, and the mail is in quirks mode, as it would be anywhere.
    ///
    /// A comment is read past only where it can't end anywhere else: it holds no `>` before its closing `-->`, so the
    /// early ends `<!-->`, `<!--->` and `--!>` are never read past, and no markup in front of the policy is taken
    /// for a comment.
    static func prolog(_ html: String) -> Range<String.UnicodeScalarView.Index>? {
        let scalars = html.unicodeScalars
        let whitespace: Set<Unicode.Scalar> = ["\t", "\n", "\u{0C}", "\r", " "]
        var index = scalars.startIndex
        if scalars.first == "\u{FEFF}" { index = scalars.index(after: index) }
        var start: String.UnicodeScalarView.Index?
        while true {
            while index < scalars.endIndex, whitespace.contains(scalars[index]) { index = scalars.index(after: index) }
            guard let close = scalars[index...].firstIndex(of: ">") else { return nil }
            let opening = String(String.UnicodeScalarView(scalars[index...].prefix(9))).lowercased()
            if opening == "<!doctype" { return (start ?? index)..<scalars.index(after: close) }
            if opening.hasPrefix("<!--") {
                let inside = scalars[index..<close].dropFirst(4)
                guard inside.count >= 2, inside.suffix(2).elementsEqual(["-", "-"]) else { return nil }
            } else if !opening.hasPrefix("<?") {
                return nil
            }
            start = start ?? index
            index = scalars.index(after: close)
        }
    }
}

/// What a navigation in a mail's web view does.
enum MailNavigation: Equatable {
    /// The mail's own document, as the web view first loads it.
    case load
    /// A tapped web link: it opens in the system browser, never in the mail.
    case openInBrowser(URL)
    /// Anything else: other links (`mailto:` until compose exists, `javascript:`), frames, forms, refreshes.
    case ignore

    /// The rule: only the first load of the mail's own document goes ahead in the web view.
    static func decide(_ url: URL?, type: WKNavigationType, isMainFrame: Bool) -> MailNavigation {
        guard let url else { return .ignore }
        let scheme = url.scheme?.lowercased()
        if type == .linkActivated {
            return scheme == "http" || scheme == "https" ? .openInBrowser(url) : .ignore
        }
        // `loadHTMLString(_:baseURL: nil)` loads the mail as `about:blank`.
        if type == .other, isMainFrame, url.absoluteString == "about:blank" { return .load }
        return .ignore
    }
}

/// How tall a mail's web view is, and when to measure it again.
///
/// The height is the bottom of the mail's own content, measured by the app's script at the end of the body, not the
/// scroll view's content size. WebKit's content is never shorter than the view, so following the content size feeds
/// the view's height back into itself: a `100vh` element, or a `height="100%"` table in a mail with no doctype, grows
/// the view without end, and a taller view never shrinks when it gets wider.
enum MailHeight {
    /// The tallest a mail's view gets, so a mail that still depends on the view's height can't grow without end.
    static let maximum: CGFloat = 40_000

    /// The app's script, run in its own world: adds a 1-point marker at the end of the body (1 point, so no margin
    /// collapses past it), and returns the lowest bottom of the marker and the body's children, counting what a
    /// child scrolls, plus what the body has below: its bottom padding and border, and its bottom margin less the
    /// last child's, which the two share when nothing comes between them (a body keeps WebKit's 8-pixel margin,
    /// decision 0068). It keeps nothing, and reaches the DOM through the prototypes, so a mail's `id` or `name` can't
    /// stand in for anything it uses. Content JavaScript being off doesn't stop it.
    static let script = """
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
    static let parsedMessage = "pillarParsed"

    /// That script, run at the end of the document in the app's own world, which the mail can't reach.
    static let parsedScript = "window.webkit.messageHandlers.\(parsedMessage).postMessage(0)"

    /// The view's height for a measured content height: whole points, at least 1, at most `maximum`.
    static func height(measured: Double) -> CGFloat {
        guard measured.isFinite else { return 1 }
        return min(max(CGFloat(measured.rounded(.up)), 1), maximum)
    }

    /// Whether a change in the page's content calls for measuring again: only once the view's width differs from
    /// the width of the last measurement. A change at the same width is what setting the height itself causes.
    static func measuresAgain(measuredAt width: CGFloat?, width now: CGFloat) -> Bool {
        guard let width else { return false }
        return abs(width - now) >= 0.5
    }
}

/// How a mail wider than its view is fitted to it (decision 0060): the page is zoomed out, as a browser's zoom
/// does, until the mail's widest content is as wide as the view, so nothing is off screen and the page never
/// scrolls sideways. The view's scroll view doesn't scroll, so content past the right edge could never be seen.
///
/// Zooming out widens the layout viewport, which turns on a mail's rules for wide screens. So a mail that says it is
/// made for the device's width first has its too-wide boxes capped (`capScript`, decision 0121), and is zoomed only
/// if it still doesn't fit.
enum MailWidth {
    /// The furthest a mail is zoomed out: a quarter of its size. A mail wider than four screens is cut off at the
    /// right rather than shown too small to read.
    static let minimumZoom: CGFloat = 0.25

    /// The app's script, run in its own world: the page's content width and its layout viewport's width, in CSS
    /// pixels, and how many boxes `capScript` has capped, as `[content, viewport, capped]`.
    static let script = """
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
    static let capScript = """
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
    static func zoom(content: Double, viewport: Double, at zoom: CGFloat) -> CGFloat {
        guard content.isFinite, viewport.isFinite, viewport > 0, content > viewport + 0.5 else { return zoom }
        return max(minimumZoom, zoom * CGFloat(viewport / content))
    }

    /// Whether a layout viewport `viewport` CSS pixels wide, at `zoom`, is the view's `width` in points. While the
    /// view is resized, WebKit can lay the content out at the new width before the viewport catches up, and a zoom
    /// worked out from that read would shrink a mail that fits.
    static func viewportMatches(_ viewport: Double, at zoom: CGFloat, width: CGFloat) -> Bool {
        viewport.isFinite && abs(CGFloat(viewport) * zoom - width) < 1
    }
}

/// One web view showing one mail's HTML, sized to its content (`MailHeight`) and zoomed out to fit its width
/// (`MailWidth`). If WebKit's content process ends,
/// as iOS does under memory pressure, it loads the mail again, up to three times for each `load(_:)`; after that it
/// reports `onGiveUp`. The count is not forgotten over time, only by loading again.
@MainActor
final class MailWebPage: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    let webView: WKWebView
    /// The page's height, each time it changes.
    var onHeight: ((CGFloat) -> Void)?
    /// The last height reported, nil until the page is measured.
    private(set) var height: CGFloat?
    /// The scroll view's zoom at the load's first measurement, before the mail shows and a reader can pinch it.
    private var openingScale: CGFloat?
    /// Called when the content process ends and the page won't load the mail again, so the caller can show the
    /// mail another way instead of leaving a blank view.
    var onGiveUp: (() -> Void)?
    private let open: @MainActor (URL) -> Void
    /// The tracker hosts whose images never load, or nil for the list the app ships.
    private let trackers: TrackerHosts?
    /// Answers the `pillar-image:` URLs the check issues tokens for (decision 0069).
    private let remoteImages: RemoteImageSchemeHandler
    private let inlineImages: MailImageSchemeHandler
    /// What shows the page: the coordinator of the view that got it last (`KeptMailPages`).
    weak var owner: AnyObject?
    /// Set while the page is kept with no view showing it (`KeptMailPages`): called if its content process ends.
    private var onKeptPageLost: (() -> Void)?
    private var sizeObservation: NSKeyValueObservation?
    private var loading: [CheckedContinuation<Void, Never>] = []
    /// The mail as last loaded, to load again after the content process ends.
    private var html: String?
    /// Attempts since the last uninterrupted stretch with a finished page.
    private var reloads = 0
    private var loadedAt: ContinuousClock.Instant?
    private let now: () -> ContinuousClock.Instant
    private static let maximumReloads = 3
    private static let recoveryInterval: Duration = .seconds(300)
    /// The view's width at the last measurement, nil until the page has loaded.
    private var measuredWidth: CGFloat?
    private var measurement = 0
    /// The last measurement never saw a viewport as wide as the view, so it left the zoom alone: fit it again on
    /// the next content change, whatever the width.
    private var fitsAgain = false
    /// A measurement at this width has already set `fitsAgain`, so a viewport that never matches can't keep the
    /// page measuring: it is fitted again once per width, not on every content change.
    private var refitted = false
    /// Reads of a viewport that doesn't match the view, waited out before a measurement gives up fitting.
    private static let staleReads = 10
    #if DEBUG
    /// For tests: each time the content process ends, whether the page loads the mail again. It reports the
    /// decision itself, so a test can wait on it rather than on time.
    var onContentProcessEnd: ((_ reloading: Bool) -> Void)?
    /// For tests: false loads the next mail with no image check, to show that nothing remote loads without it.
    var checksRemoteImages = true
    /// For tests: whether a measurement is under way or a fit is still owed, so a test can wait for the page to settle
    /// rather than for a time (decision 0176). A measurement that a newer one replaces ends at its next step. One that
    /// gave up on a viewport that never matched the view reports its height and owes a fit (`fitsAgain`), which the next
    /// content change makes. So this goes false once the newest measurement has fitted the page and reported its
    /// height, or has given up a second time at the same width, when the page keeps its zoom until the width changes.
    var isMeasuring: Bool { measurementsUnderWay > 0 || fitsAgain }
    private var measurementsUnderWay = 0
    #endif

    /// `images`: where the mail's `cid:` images come from, or nil to show none. `trackers`: the hosts whose images
    /// never load, or nil for the list the app ships (`TrackerHosts.txt`). `fetcher`: how approved remote images
    /// are fetched, or nil for the app's own (`RemoteImageFetcher`). `fetchSlots`: the places fetches wait for, or
    /// nil for the app's one set, which every page shares.
    init(open: @escaping @MainActor (URL) -> Void = MailWebPage.openInBrowser, images: MailImages? = nil,
         trackers: TrackerHosts? = nil, fetcher: (any RemoteImageFetching)? = nil,
         fetchSlots: RemoteImageFetchSlots? = nil, remoteImageCache: RemoteImageCache? = nil,
         now: @escaping () -> ContinuousClock.Instant = { .now }) {
        self.now = now
        self.open = open
        self.trackers = trackers
        remoteImages = RemoteImageSchemeHandler(fetcher: fetcher ?? RemoteImageFetcher.shared,
                                                slots: fetchSlots ?? .shared, cache: remoteImageCache)
        inlineImages = MailImageSchemeHandler(images: images)
        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(inlineImages, forURLScheme: InlineImages.scheme)
        configuration.setURLSchemeHandler(remoteImages, forURLScheme: RemoteImages.scheme)
        // No cookies, cache or storage kept between mails, or with anything else.
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        #if !os(macOS)
        configuration.dataDetectorTypes = []
        #endif
        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 1), configuration: configuration)
        super.init()
        webView.navigationDelegate = self
        // Held weakly, as the controller holds its handlers for as long as the web view lives.
        configuration.userContentController.add(
            WeakScriptMessageHandler(self), contentWorld: .defaultClient, name: MailHeight.parsedMessage)
        configuration.userContentController.addScriptMessageHandler(
            RemoteImageCheck(self), contentWorld: .defaultClient, name: RemoteImages.messageName)
        #if os(macOS)
        // Not the iPhone's code: macOS's web view has no scroll view to stop or watch. Its page is light, as on the
        // iPhone, and a new frame stands in for a new content size, so it is measured again at a new width.
        webView.appearance = NSAppearance(named: .aqua)
        webView.underPageBackgroundColor = .white
        frameObservation = FrameObservation(of: webView) { [weak self] in self?.contentChanged() }
        #else
        // The thread's scroll view scrolls; the mail is as tall as its content and never scrolls inside.
        webView.scrollView.isScrollEnabled = false
        webView.scrollView.bounces = false
        webView.scrollView.showsVerticalScrollIndicator = false
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.isOpaque = true
        webView.backgroundColor = .white
        webView.scrollView.backgroundColor = .white
        webView.overrideUserInterfaceStyle = .light
        // A new content size is WebKit's sign it has laid the page out again, such as at a new width.
        sizeObservation = webView.scrollView.observe(\.contentSize) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.contentChanged() }
        }
        #endif
    }

    #if os(macOS)
    private var frameObservation: FrameObservation?

    static func openInBrowser(_ url: URL) { NSWorkspace.shared.open(url) }
    #else
    static func openInBrowser(_ url: URL) { UIApplication.shared.open(url) }
    #endif

    /// Loads `html` with the https images the check approves and nothing else remote, and returns once the page
    /// has loaded, approved images and all. Throws, loading nothing, if the tracker list can't be read or the
    /// content rule list can't be compiled: a mail is never shown without them.
    func load(_ html: String) async throws {
        reloads = 0
        try await show(html)
    }

    /// Whether the mail is loaded and measured with every image it asked for, so it can be shown again as it is.
    var isComplete: Bool {
        loadedAt != nil && height != nil && remoteImages.hasEveryImage && inlineImages.hasEveryImage
    }

    /// No view shows the page now. It reports nothing and isn't measured until `endKeeping()`, and if its content
    /// process ends it calls `onLost` rather than loading a mail nobody is reading.
    func beginKeeping(onLost: @escaping () -> Void) {
        onHeight = nil
        onGiveUp = nil
        onKeptPageLost = onLost
    }

    func endKeeping() { onKeptPageLost = nil }

    #if DEBUG
    /// For tests that share one page instead of making a new one each (PILLAR-401, decision 0183): a new web view costs
    /// a new content process, about 0.8 s, and a load into this one about 10 ms. Puts the page back as `init` left it, so
    /// nothing one test did reaches the next: no callbacks, the image check on, no load under way, nothing in its data
    /// store (cookies, storage, WebKit's memory cache), a blank document in place of the last mail (its DOM, viewport,
    /// rule lists and scripts), full size at no zoom or scroll, and nothing remembered of the last load. A load still
    /// under way ends with the blank one's. Throws only if the blank document can't load, when the caller should make a
    /// new page instead. The caller removes the view from its window and sets its frame, as for a new page.
    func resetForNextTest() async throws {
        onHeight = nil
        onGiveUp = nil
        onContentProcessEnd = nil
        owner = nil
        onKeptPageLost = nil
        checksRemoteImages = true
        webView.stopLoading()
        let store = webView.configuration.websiteDataStore
        await store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
        try await load("")
        // Forget the blank load as well: what a new page has before its first load. A measurement of it still under
        // way ends at its next step, as when a newer one replaces it.
        html = nil
        height = nil
        openingScale = nil
        loadedAt = nil
        reloads = 0
        measurement += 1
        measuredWidth = nil
        fitsAgain = false
        refitted = false
        webView.pageZoom = 1
        #if !os(macOS)
        webView.scrollView.setZoomScale(1, animated: false)
        webView.scrollView.contentOffset = .zero
        #endif
    }
    #endif

    /// Undoes the reader's pinch zoom, so the mail opens again as a new page would. `pageZoom`, which fits a wide mail
    /// to the view, stays.
    func undoReaderZoom() {
        #if !os(macOS)
        let scrollView = webView.scrollView
        guard let openingScale, scrollView.zoomScale != openingScale || scrollView.contentOffset != .zero else { return }
        scrollView.setZoomScale(openingScale, animated: false)
        scrollView.contentOffset = .zero
        #endif
    }

    private func show(_ html: String) async throws {
        let trackers = try trackers ?? Self.bundledTrackers.get()
        let rules = try await Self.ruleList(MailHTML.rules)
        self.html = html
        loadedAt = nil
        openingScale = nil
        measuredWidth = nil
        measurement += 1
        fitsAgain = false
        refitted = false
        webView.pageZoom = 1
        let controller = webView.configuration.userContentController
        controller.removeAllContentRuleLists()
        controller.add(rules)
        // A new token for the hold, and none of the last load's tokens left: each load is checked afresh.
        let hold = remoteImages.begin(trackers: trackers)
        inlineImages.begin()
        controller.removeAllUserScripts()
        // Restore the viewport before the image check reads layout, and before the parsed message measures it.
        controller.addUserScript(WKUserScript(
            source: MailHTML.viewport, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        var checks = true
        #if DEBUG
        checks = checksRemoteImages
        #endif
        if checks {
            controller.addUserScript(WKUserScript(
                source: RemoteImages.script(hold: hold), injectionTime: .atDocumentEnd, forMainFrameOnly: true,
                in: .defaultClient))
        }
        // After the check, which reads every declared size before its first `await`, so the held boxes' styles
        // never reach it.
        controller.addUserScript(WKUserScript(
            source: MailHTML.heldImages, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        #if DEBUG
        if !checks {
            controller.addUserScript(WKUserScript(
                source: MailHeight.parsedScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true,
                in: .defaultClient))
        }
        #endif
        await withCheckedContinuation { continuation in
            loading.append(continuation)
            webView.loadHTMLString(MailHTML.document(html), baseURL: nil)
        }
    }

    /// The check's message: its references, answered with a decision and tokens for each, or that it is done.
    fileprivate func checkRemoteImages(_ message: WKScriptMessage) async -> Any? {
        guard message.frameInfo.isMainFrame else { return nil }
        if let body = message.body as? [String: Any], body["done"] != nil {
            remoteImages.release()
            return nil
        }
        let references = RemoteImages.references(from: message.body)
        let decisions = RemoteImages.decide(references, trackers: remoteImages.trackers)
        let replies = zip(references, decisions).map { reference, decision in
            let tokens = decision.allowed.map { url -> Any in url.map { remoteImages.token(for: $0) } ?? NSNull() }
            let ratioURL: URL?
            if case .image(_, _, nil, let sources) = reference.kind, sources.isEmpty,
               decision.allowed.count == 1 {
                ratioURL = decision.allowed[0]
            } else {
                ratioURL = nil
            }
            return (pixel: decision.isPixel, tokens: tokens, ratioURL: ratioURL)
        }
        let hints = await remoteImages.knownDimensions(for: replies.compactMap(\.ratioURL))
        return replies.map { reply -> [String: Any] in
            var answer: [String: Any] = ["pixel": reply.pixel, "tokens": reply.tokens]
            if let url = reply.ratioURL, let dimensions = hints[url] {
                answer["ratio"] = "\(dimensions.width) / \(dimensions.height)"
            }
            return answer
        }
    }

    /// The tracker list the app ships, read once per launch.
    private static let bundledTrackers = Result { try TrackerHosts.bundled() }

    /// Each content rule list by its JSON, compiled once per launch.
    private static var compiled: [String: Task<WKContentRuleList, any Error>] = [:]

    private static func ruleList(_ json: String) async throws -> WKContentRuleList {
        if let task = compiled[json], let rules = try? await task.value { return rules }
        let identifier = "pillar.mail.rules." + SHA256.hash(data: Data(json.utf8))
            .prefix(8).map { String(format: "%02x", $0) }.joined()
        let task = Task { @MainActor in
            let list = try await WKContentRuleListStore.default().compileContentRuleList(
                forIdentifier: identifier, encodedContentRuleList: json)
            guard let list else { throw CocoaError(.featureUnsupported) }
            return list
        }
        compiled[json] = task
        return try await task.value
    }

    private func finishLoading() {
        let waiting = loading
        loading = []
        for continuation in waiting { continuation.resume() }
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        // A link with a target opens no frame: targetFrame is nil, and it is decided as the main frame's.
        let isMainFrame = action.targetFrame?.isMainFrame ?? true
        switch MailNavigation.decide(action.request.url, type: action.navigationType, isMainFrame: isMainFrame) {
        case .load:
            return .allow
        case .openInBrowser(let url):
            open(url)
            return .cancel
        case .ignore:
            return .cancel
        }
    }

    private func contentChanged() {
        guard onKeptPageLost == nil else { return }
        let newWidth = MailHeight.measuresAgain(measuredAt: measuredWidth, width: webView.bounds.width)
        guard fitsAgain || newWidth else { return }
        if newWidth { refitted = false }
        // At a new width the mail may fit at a larger zoom, or need a smaller one: fit it again from full size.
        webView.pageZoom = 1
        measure()
    }

    /// Fits the mail's width (`MailWidth`), then measures its content and reports the view's height, in points: the
    /// content's CSS height at the page's zoom. Only the newest measurement reports.
    private func measure() {
        measuredWidth = webView.bounds.width
        fitsAgain = false
        measurement += 1
        let this = measurement
        #if DEBUG
        measurementsUnderWay += 1
        #endif
        Task {
            #if DEBUG
            defer { measurementsUnderWay -= 1 }
            #endif
            // A zoomed-out page lays out wider, which can widen the content again, so zoom up to three times. A
            // read whose viewport isn't yet the view's width is from mid-resize: wait for the next frame and read
            // again, and if it never matches, keep the zoom and fit again on the next content change,
            // once for each width.
            var zooms = 0
            var stale = 0
            var capped = false
            while zooms < 3 {
                let value = try? await webView.evaluateJavaScript(MailWidth.script, in: nil, contentWorld: .defaultClient)
                guard this == measurement else { return }
                guard let widths = value as? [NSNumber], widths.count == 3 else { break }
                let viewport = widths[1].doubleValue
                guard MailWidth.viewportMatches(viewport, at: webView.pageZoom, width: webView.bounds.width) else {
                    stale += 1
                    if stale >= Self.staleReads {
                        fitsAgain = !refitted
                        refitted = true
                        break
                    }
                    try? await Task.sleep(for: .milliseconds(20))
                    guard this == measurement else { return }
                    continue
                }
                let zoom = MailWidth.zoom(content: widths[0].doubleValue, viewport: viewport, at: webView.pageZoom)
                // Too wide at full size, or capped by an earlier measurement: work its caps out afresh before any
                // zoom, then read the widths again.
                if !capped, webView.pageZoom == 1, zoom != 1 || widths[2].intValue > 0 {
                    capped = true
                    _ = try? await webView.evaluateJavaScript(
                        MailWidth.capScript, in: nil, contentWorld: .defaultClient)
                    guard this == measurement else { return }
                    continue
                }
                if zoom == webView.pageZoom { break }
                webView.pageZoom = zoom
                zooms += 1
            }
            let value = try? await webView.evaluateJavaScript(MailHeight.script, in: nil, contentWorld: .defaultClient)
            guard this == measurement, let measured = (value as? NSNumber)?.doubleValue else { return }
            let height = MailHeight.height(measured: measured * webView.pageZoom)
            self.height = height
            #if !os(macOS)
            openingScale = openingScale ?? webView.scrollView.zoomScale
            #endif
            onHeight?(height)
        }
    }

    /// The mail's markup is parsed: measure it now, before its images have loaded. The finished load measures again.
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == MailHeight.parsedMessage, message.frameInfo.isMainFrame else { return }
        measure()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loadedAt = now()
        measure()
        finishLoading()
    }

    /// iOS ended WebKit's content process, and the page is gone: load the mail again, rule list first.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        finishLoading()
        if let onKeptPageLost {
            onKeptPageLost()
            return
        }
        if let loadedAt, loadedAt.duration(to: now()) >= Self.recoveryInterval {
            reloads = 0
        }
        loadedAt = nil
        let reloading = html != nil && reloads < Self.maximumReloads
        #if DEBUG
        onContentProcessEnd?(reloading)
        #endif
        guard reloading, let html else {
            if html != nil { onGiveUp?() }
            return
        }
        reloads += 1
        Task {
            do { try await show(html) } catch { onGiveUp?() }
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        navigationFailed()
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
                 withError error: any Error) {
        navigationFailed()
    }

    private func navigationFailed() {
        finishLoading()
        measurement += 1
        measuredWidth = nil
        fitsAgain = false
        onGiveUp?()
    }
}

/// Passes the image check's messages on to a page it holds weakly, and its answer back to the check.
@MainActor
private final class RemoteImageCheck: NSObject, WKScriptMessageHandlerWithReply {
    private weak var page: MailWebPage?

    init(_ page: MailWebPage) {
        self.page = page
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
        Task { replyHandler(await page?.checkRemoteImages(message), nil) }
    }
}

/// Passes script messages on to a handler it holds weakly, so the web view's configuration doesn't keep its page.
@MainActor
private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    private weak var target: (any WKScriptMessageHandler)?

    init(_ target: any WKScriptMessageHandler) {
        self.target = target
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(controller, didReceive: message)
    }
}

#if os(macOS)
/// Watches a view's frame for its page, and stops watching when the page lets it go, as the iPhone's
/// `NSKeyValueObservation` does. Notification center keeps a block's registration until it is removed, so dropping
/// the token alone would leave one behind for each page.
private final class FrameObservation {
    private let token: any NSObjectProtocol

    @MainActor
    init(of view: NSView, onChange: @escaping @MainActor @Sendable () -> Void) {
        view.postsFrameChangedNotifications = true
        token = NotificationCenter.default.addObserver(
            forName: NSView.frameDidChangeNotification, object: view, queue: .main
        ) { _ in
            MainActor.assumeIsolated { onChange() }
        }
    }

    deinit {
        NotificationCenter.default.removeObserver(token)
    }
}
#endif

#if !os(macOS)
/// A message's HTML body in the thread: a web view with scripts off, https images that aren't likely tracking
/// pixels loaded through the app, and all other remote content blocked, as tall as the mail. Shows the mail as plain text instead if the web view
/// can't be made safe, or has stopped loading the mail after its content process ended too often.
struct MailWebView<Footer: View>: View {
    let html: String
    let accessibilityID: String
    /// Where its `cid:` images come from (FR-27), or nil to show none.
    var images: MailImages?
    var remoteImageCache: RemoteImageCache?
    @ViewBuilder var footer: () -> Footer
    @Environment(\.keptMailPages) private var keptPages
    @State private var measuredHeight: CGFloat?
    @State private var reopened = ReopenedMailPage()
    @State private var failed = false
    #if DEBUG
    /// Tests: told the text the fallback shows when it appears. SwiftUI's `Text` has no view or accessibility
    /// element a hosted test can read while no assistive technology runs.
    var onFallbackShown: ((String) -> Void)?
    #endif

    private var pageKey: KeptMailPages.Key {
        KeptMailPages.Key(messageID: images?.messageID ?? accessibilityID, html: html, parts: images?.parts ?? [])
    }

    var body: some View {
        // A kept page's height is known before its view is made, so the view starts at its full size.
        let height = measuredHeight ?? reopened.height(of: pageKey, in: keptPages)
        VStack(alignment: .leading, spacing: 6) {
            if failed {
                let text = HTMLText.plainText(fromHTML: html)
                PlainMailText(text: text)
                    .accessibilityIdentifier(accessibilityID)
                    .padding(.top, 4)
                    .padding(.horizontal)
                    #if DEBUG
                    .onAppear { onFallbackShown?(text) }
                    #endif
                footer()
            } else {
                // Start the page immediately at its real width. The first measurement sizes the web view and
                // shows its footer together, even when the mail is still waiting for its images.
                MailWebRepresentable(
                    html: html, accessibilityID: accessibilityID, images: images,
                    remoteImageCache: remoteImageCache, keptPages: keptPages, pageKey: pageKey, reopened: reopened,
                    height: $measuredHeight, failed: $failed)
                    .frame(height: height ?? 28)
                    .opacity(height == nil ? 0 : 1)
                    .accessibilityHidden(height == nil)
                    .overlay {
                        if height == nil {
                            Color.clear
                                .accessibilityElement()
                                .accessibilityLabel("Loading message")
                        }
                    }
                    .padding(.top, 4)
                if height != nil { footer() }
            }
        }
    }
}

/// The kept page a `MailWebView` reopens with, taken once, when its body first asks for the height.
@MainActor
private final class ReopenedMailPage {
    private var asked = false
    private var page: MailWebPage?
    private var height: CGFloat?

    func height(of key: KeptMailPages.Key, in keptPages: KeptMailPages?) -> CGFloat? {
        if !asked {
            asked = true
            page = keptPages?.take(key)
            height = page?.height
        }
        return height
    }

    /// Hands the page to the view that shows it, once.
    func claim() -> MailWebPage? {
        defer { page = nil }
        return page
    }
}

private struct MailWebRepresentable: UIViewRepresentable {
    /// The page the view shows, and what `KeptMailPages` needs to keep it afterwards.
    @MainActor
    final class Coordinator {
        let page: MailWebPage
        let isReopened: Bool
        let key: KeptMailPages.Key
        let keptPages: KeptMailPages?
        let generation: Int

        init(page: MailWebPage, isReopened: Bool, key: KeptMailPages.Key, keptPages: KeptMailPages?) {
            self.page = page
            self.isReopened = isReopened
            self.key = key
            self.keptPages = keptPages
            generation = keptPages?.generation ?? 0
            keptPages?.show(page, for: key, owner: self)
        }
    }

    let html: String
    let accessibilityID: String
    let images: MailImages?
    let remoteImageCache: RemoteImageCache?
    let keptPages: KeptMailPages?
    let pageKey: KeptMailPages.Key
    let reopened: ReopenedMailPage
    @Binding var height: CGFloat?
    @Binding var failed: Bool

    func makeCoordinator() -> Coordinator {
        // The second look is for a view made again in the same thread, such as one scrolled back into it.
        let kept = reopened.claim() ?? keptPages?.take(pageKey)
        return Coordinator(page: kept ?? MailWebPage(images: images, remoteImageCache: remoteImageCache),
                           isReopened: kept != nil, key: pageKey, keptPages: keptPages)
    }

    func makeUIView(context: Context) -> WKWebView {
        let page = context.coordinator.page
        page.webView.accessibilityIdentifier = accessibilityID
        page.onHeight = { height = $0 }
        let html = html, failed = $failed
        page.onGiveUp = { failed.wrappedValue = true }
        if context.coordinator.isReopened { return page.webView }
        Task {
            do { try await page.load(html) } catch { failed.wrappedValue = true }
        }
        return page.webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        let coordinator = context.coordinator
        // A closing thread's page may be in the thread opened after it by now.
        guard coordinator.keptPages == nil || coordinator.page.owner === coordinator else { return }
        coordinator.page.onHeight = { height = $0 }
    }

    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        coordinator.keptPages?.keep(coordinator.page, for: coordinator.key, owner: coordinator,
                                    generation: coordinator.generation)
    }
}
#endif
