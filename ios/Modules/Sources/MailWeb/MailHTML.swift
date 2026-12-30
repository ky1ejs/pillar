import Foundation
import PillarSync
// WebKit brings in UIKit's colours on the iPhone and AppKit's on the Mac, which `linkColor` reads. The tint it asks for by
// name is in the app's asset catalogue, not the module's: it is each app's own accent colour.
import WebKit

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
public enum MailHTML {
    /// The policy every mail is loaded under, the same for every mail: no script, no frame, no form, no base URL,
    /// and nothing remote. Images may come from `cid:`, the message's own parts, and `pillar-image:`, the remote
    /// images the check approved.
    static let contentSecurityPolicy = [
        "default-src 'none'", "style-src 'unsafe-inline'", "img-src data: cid: \(RemoteImages.scheme):",
        "font-src data:", "media-src data:", "form-action 'none'", "base-uri 'none'",
    ].joined(separator: "; ")

    /// The content rule list, in WebKit's JSON: block every load whose URL has an authority (`scheme://`). The mail
    /// itself is `about:blank`, and `data:`, `cid:` and `pillar-image:` URLs have no authority, so they still load.
    public static let rules = #"[{"trigger":{"url-filter":"^[a-z0-9+.-]+://"},"action":{"type":"block"}}]"#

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
    public static let heldImages = """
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
    public static let viewport = """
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
    public static func document(_ html: String) -> String {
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
