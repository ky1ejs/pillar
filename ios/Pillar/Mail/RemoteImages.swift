import Foundation

/// The hosts whose images never load (FR-25, decision 0063): mail-sending services' tracking domains, from
/// `TrackerHosts.txt` beside this file. A host on the list blocks itself and every subdomain of it.
struct TrackerHosts: Equatable, Sendable {
    /// Lower-case host names, each made only of letters, digits, `.` and `-`. A one-label name such as `localhost`
    /// is allowed (the tests use it); the shipped list has none (`theShippedListHasAtLeastFifteenHosts`).
    let hosts: [String]

    /// The list from `text`, a host a line, with `#` comments. A line that isn't a plain host name is skipped.
    init(text: String) {
        var seen = Set<String>()
        hosts = text.split(whereSeparator: \.isNewline).compactMap { line in
            let host = line.prefix { $0 != "#" }.trimmingCharacters(in: .whitespaces).lowercased()
            guard Self.isPlainHost(host), seen.insert(host).inserted else { return nil }
            return host
        }
    }

    #if DEBUG
    /// Tests: a list of these hosts, read as the file is.
    init(_ hosts: [String]) {
        self.init(text: hosts.joined(separator: "\n"))
    }
    #endif

    enum Failure: Error {
        /// The app has no `TrackerHosts.txt`, or it can't be read.
        case missing
    }

    /// The list the app ships. Throws if the file is missing, so a mail is never loaded without it.
    static func bundled(in bundle: Bundle = .main) throws -> TrackerHosts {
        guard let url = bundle.url(forResource: "TrackerHosts", withExtension: "txt"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { throw Failure.missing }
        return TrackerHosts(text: text)
    }

    /// Whether `host` is a listed host or a subdomain of one: `t.awstrack.me` is, `notawstrack.me` isn't. A trailing
    /// dot (`awstrack.me.`) is ignored.
    func contains(host: String) -> Bool {
        var host = host.lowercased()
        while host.hasSuffix(".") { host.removeLast() }
        return hosts.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    /// Whether `host` is made only of dot-separated labels of lower-case letters, digits and inner hyphens.
    static func isPlainHost(_ host: String) -> Bool {
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        return labels.allSatisfy { label in
            !label.isEmpty && !label.hasPrefix("-") && !label.hasSuffix("-")
                && label.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-" }
        }
    }
}

/// Which of a mail's remote images load, decided from WebKit's own parse of the mail (FR-25, decisions 0063 and
/// 0069).
///
/// Nothing remote loads in a mail's web view: its content rule list and policy block every `http(s)` URL. Once
/// WebKit has parsed the mail, `script` runs in the app's own content world and reports each remote image reference
/// it finds in the DOM and the CSSOM as a `Reference`. `decide` judges them by 0063's rules, and the page answers
/// with a token for each URL it allows. The script then points that reference, in place, at
/// `pillar-image:<token>`, which `RemoteImageSchemeHandler` fetches. An image the check misses or refuses keeps its
/// `https` URL, which WebKit never loads, so the check fails closed.
enum RemoteImages {
    /// The app's URL scheme for approved remote images. A URL in it has no authority, as `cid:` has none, so the
    /// content rule list lets it through, and the policy's `img-src` names it.
    static let scheme = "pillar-image"

    /// The name of the message the check posts its references on, and gets the tokens back from.
    static let messageName = "pillarImages"

    /// A remote image reference the check found in the mail.
    struct Reference: Equatable {
        enum Kind: Equatable {
            /// An `<img>`, an `<input type="image">` or an `<svg>` `<image>`, judged by 0063's rules. `urls` are its
            /// `src` (or `href`), then each `srcset` candidate.
            case image(hidden: Bool, width: Double?, height: Double?, sources: [Int])
            /// A `<source>` in a `<picture>`, which loads only if its picture's `<img>` isn't a pixel: one URL per
            /// `srcset` candidate. Its declared size is the one WebKit lays the `<img>` out at when it picks it.
            case source(width: Double?, height: Double?)
            /// A CSS `url()` (inline or in a style sheet) or a `background` attribute, judged by its host alone.
            case url
        }

        let kind: Kind
        /// Each URL as WebKit resolved it, or nil where it couldn't be.
        let urls: [URL?]
    }

    /// What the page does with one reference.
    struct Decision: Equatable {
        /// A likely tracking pixel: the script takes it out of loading and showing (no broken-image mark, no alt text).
        let isPixel: Bool
        /// For each of the reference's URLs, the one to fetch, or nil where it stays blocked.
        let allowed: [URL?]
    }

    /// Whether `url` is one an image may be fetched from: `https` at a host not on the list. `RemoteImageFetcher`
    /// asks again before every request and every redirect.
    static func allows(_ url: URL, trackers: TrackerHosts) -> Bool {
        guard url.scheme?.lowercased() == "https", let host = url.host(percentEncoded: false), !host.isEmpty
        else { return false }
        return !trackers.contains(host: host)
    }

    /// 0063's rules on the references. An image is a likely tracking pixel when it is declared tiny (width and
    /// height both 0 or 1 pixels, or one of them 0 or 1 and the other not declared), hidden, or names any URL at a
    /// tracker host; a `<picture>`'s `<img>` also when any of its sources is declared tiny, since WebKit lays the
    /// `<img>` out at the size of the source it picks. A pixel's `<picture>` sources load nothing either. Every
    /// other URL loads if it is allowed.
    static func decide(_ references: [Reference], trackers: TrackerHosts) -> [Decision] {
        let tiny: (Double?) -> Bool = { $0.map { $0 <= 1 } ?? false }
        let declaredTiny = { (width: Double?, height: Double?) in
            (tiny(width) && (tiny(height) || height == nil)) || (tiny(height) && width == nil)
        }
        let tinySources = Set(references.indices.filter { index in
            guard case .source(let width, let height) = references[index].kind else { return false }
            return declaredTiny(width, height)
        })
        var pixelSources = Set<Int>()
        var decisions = references.map { reference -> Decision in
            let allowed = reference.urls.map { url in url.flatMap { allows($0, trackers: trackers) ? $0 : nil } }
            guard case .image(let hidden, let width, let height, let sources) = reference.kind else {
                return Decision(isPixel: false, allowed: allowed)
            }
            let atTracker = reference.urls.contains { url in
                url?.host(percentEncoded: false).map(trackers.contains(host:)) ?? false
            }
            let isPixel = hidden || atTracker || declaredTiny(width, height) || !tinySources.isDisjoint(with: sources)
            if isPixel { pixelSources.formUnion(sources) }
            return Decision(isPixel: isPixel, allowed: isPixel ? allowed.map { _ in nil } : allowed)
        }
        for index in pixelSources where decisions.indices.contains(index) {
            decisions[index] = Decision(isPixel: false, allowed: decisions[index].allowed.map { _ in nil })
        }
        return decisions
    }

    /// The references in the check's message: an array with one object per reference. Anything that isn't one
    /// reads as a reference with no URLs, so the answer stays aligned with what the script sent.
    static func references(from body: Any) -> [Reference] {
        guard let list = body as? [Any] else { return [] }
        return list.map { item in
            let object = item as? [String: Any] ?? [:]
            let urls = (object["urls"] as? [Any] ?? []).map { ($0 as? String).flatMap(URL.init(string:)) }
            let number = { (key: String) in (object[key] as? NSNumber)?.doubleValue }
            switch object["kind"] as? String {
            case "image":
                let sources = (object["sources"] as? [Any] ?? []).compactMap { ($0 as? NSNumber)?.intValue }
                return Reference(kind: .image(hidden: (object["hidden"] as? Bool) ?? false, width: number("width"),
                                              height: number("height"), sources: sources), urls: urls)
            case "source":
                return Reference(kind: .source(width: number("width"), height: number("height")), urls: urls)
            default:
                return Reference(kind: .url, urls: urls)
            }
        }
    }

    /// The check, run at the end of the document in the app's own content world, which content JavaScript being
    /// off doesn't stop and the mail can't reach. `hold` names a request the scheme handler keeps open until the
    /// check is done, so the page's load waits for the images the check lets through.
    ///
    /// It reaches the DOM through the prototypes (`get` and `call` look a name up from the object's prototype, past
    /// any `name` or `id` the mail gives an element), as `MailHeight.script` does. One pass over the image elements,
    /// the elements with a `background` or `style` attribute, and one over the style sheets' rules.
    ///
    /// Sizes are read as WebKit reads them: each image's (and each `<picture>` source's) `width` and `height`
    /// attributes and its own `width`, `height`, `max-width` and `max-height` style, physical or logical, are
    /// copied onto two probe `<img>`s in a closed shadow root, where the mail's style sheets don't reach, and WebKit
    /// lays them out. The probes have no image and size containment, with a different natural size each, so a
    /// dimension the mail declared comes out the same on both, and one it didn't (or declared in a way WebKit
    /// ignores) doesn't. An `<svg>` `<image>` gets one probe `<image>` in an `<svg>` that isn't laid out, whose
    /// computed size stays `auto` where it declares none; where it declares one, its laid-out size counts.
    ///
    /// Hidden is read from the style WebKit computed for the image itself: `display:none`, `opacity` 0 (as WebKit
    /// clamps and works it out, so `calc(0)` and `-1` count), or `visibility` hidden or collapse where its parent's
    /// isn't, whether from its inline style, a presentation attribute or a style sheet rule, or where the image's
    /// own inline style or attribute declares it, whatever its parent's; or the `hidden` attribute.
    static func script(hold: String) -> String {
        let constants = "const handler = window.webkit.messageHandlers.\(messageName);"
            + "const scheme = '\(scheme):'; const holdToken = '\(hold)';"
        return "(async () => {" + constants + checkBody + "})().finally(() => { " + MailHeight.parsedScript + " })"
    }

    private static let checkBody = #"""
        const get = (target, name) => Reflect.get(Object.getPrototypeOf(target), name, target);
        const call = (target, name, ...args) => Reflect.apply(get(target, name), target, args);
        const attribute = (element, name) => call(element, 'getAttribute', name);
        const HTML = 'http://www.w3.org/1999/xhtml', SVG = 'http://www.w3.org/2000/svg';
        const XLINK = 'http://www.w3.org/1999/xlink';
        const root = get(document, 'documentElement');
        const create = (name) => call(document, 'createElement', name);
        const hold = create('img');
        call(hold, 'setAttribute', 'hidden', '');
        call(hold, 'setAttribute', 'alt', '');
        call(hold, 'setAttribute', 'src', scheme + holdToken);
        if (root) { call(root, 'appendChild', hold); }
        const resolve = (raw) => {
          if (raw === null || raw === undefined) { return null; }
          try { return new URL(raw, 'about:blank').href; } catch (error) { return null; }
        };
        const space = /[\t\n\f\r ]/;
        // A srcset's candidates, as [url, descriptors], read as HTML's srcset parser reads them.
        const candidates = (text) => {
          const out = [];
          let i = 0;
          while (i < text.length) {
            while (i < text.length && (space.test(text[i]) || text[i] === ',')) { i++; }
            if (i >= text.length) { break; }
            let j = i;
            while (j < text.length && !space.test(text[j])) { j++; }
            let url = text.slice(i, j), descriptors = '';
            if (/,+$/.test(url)) {
              url = url.replace(/,+$/, '');
              i = j;
            } else {
              let k = j, depth = 0;
              while (k < text.length && (text[k] !== ',' || depth > 0)) {
                if (text[k] === '(') { depth++; } else if (text[k] === ')' && depth > 0) { depth--; }
                k++;
              }
              descriptors = text.slice(j, k).trim();
              i = k + 1;
            }
            out.push([url, descriptors]);
          }
          return out;
        };
        const cssURL = /url\(\s*(?:"((?:[^"\\]|\\[\s\S])*)"|'((?:[^'\\]|\\[\s\S])*)'|([^"'()\s]*))\s*\)/g;
        const unescape = (text) => text.replace(/\\(?:([0-9a-fA-F]{1,6})[\t\n\f\r ]?|([\s\S]))/g,
          (match, hex, character) => {
            if (character !== undefined) { return character; }
            try { return String.fromCodePoint(parseInt(hex, 16)); } catch (error) { return '�'; }
          });
        const cssURLs = (value) => Array.from(value.matchAll(cssURL),
          (match) => resolve(unescape(match[1] ?? match[2] ?? match[3] ?? '')));
        const references = [], apply = [];
        // The CSS declarations in `style` that name a URL, as one reference.
        const styleReference = (style) => {
          const properties = [];
          for (let i = 0; i < style.length; i++) {
            const name = style.item(i), value = style.getPropertyValue(name);
            if (value.includes('url(')) { properties.push([name, value]); }
          }
          if (properties.length === 0) { return; }
          references.push({ kind: 'url', urls: properties.flatMap(([, value]) => cssURLs(value)) });
          apply.push((answer) => {
            let index = 0;
            for (const [name, value] of properties) {
              const priority = style.getPropertyPriority(name);
              const next = value.replace(cssURL, (match) => {
                const token = answer.tokens[index++];
                return token ? 'url("' + scheme + token + '")' : match;
              });
              if (next !== value) { style.setProperty(name, next, priority); }
            }
          });
        };
        const srcset = (text, tokens) => candidates(text).map(([url, descriptors], index) =>
          ((tokens[index] ? scheme + tokens[index] : url) + (descriptors ? ' ' + descriptors : ''))).join(', ');
        // The probes that read declared sizes, one for each distinct set of size attributes and styles.
        const sizeNames = ['width', 'height', 'max-width', 'max-height', 'inline-size', 'block-size',
          'max-inline-size', 'max-block-size'];
        const probes = new Map();
        let probeHost = null, shadow = null, svgBox = null;
        const createSVG = (name) => call(document, 'createElementNS', SVG, name);
        const probeRoot = () => {
          if (shadow) { return shadow; }
          probeHost = create('div');
          call(probeHost, 'setAttribute', 'style', 'all:initial!important;display:block!important;'
            + 'position:absolute!important;left:0!important;top:0!important;width:100%!important;'
            + 'height:1000px!important;visibility:hidden!important;overflow:hidden!important');
          call(root, 'appendChild', probeHost);
          shadow = call(probeHost, 'attachShadow', { mode: 'closed' });
          const sheet = create('style');
          call(sheet, 'append', 'img{display:inline-block;contain:size}'
            + '.a{contain-intrinsic-size:10007px 20011px}.b{contain-intrinsic-size:10009px 20021px}');
          call(shadow, 'append', sheet);
          return shadow;
        };
        // The declared size of an <img>, an <input type="image"> or a <picture>'s <source>: two probe <img>s
        // with its size attributes and styles, which WebKit lays out.
        const probe = (element, style) => {
          const width = attribute(element, 'width'), height = attribute(element, 'height');
          const values = sizeNames.map((name) => (style ? style.getPropertyValue(name) : ''));
          if (width === null && height === null && values.every((value) => value === '')) { return null; }
          const key = JSON.stringify(['img', width, height, values]);
          if (probes.has(key)) { return probes.get(key); }
          const box = probeRoot();
          const pair = ['a', 'b'].map((name) => {
            const image = create('img');
            call(image, 'setAttribute', 'class', name);
            if (width !== null) { call(image, 'setAttribute', 'width', width); }
            if (height !== null) { call(image, 'setAttribute', 'height', height); }
            const imageStyle = get(image, 'style');
            sizeNames.forEach((size, index) => { if (values[index]) { imageStyle.setProperty(size, values[index]); } });
            call(box, 'append', image);
            return image;
          });
          probes.set(key, pair);
          return pair;
        };
        // Whether an <svg> <image> declares each dimension: a probe <image> with its size attributes and style, in
        // an <svg> that isn't laid out, where an undeclared size (or one WebKit ignores) stays `auto`.
        const svgProbe = (element, style) => {
          const width = attribute(element, 'width'), height = attribute(element, 'height');
          const values = ['width', 'height'].map((name) => (style ? style.getPropertyValue(name) : ''));
          if (width === null && height === null && values.every((value) => value === '')) { return null; }
          const key = JSON.stringify(['svg', width, height, values]);
          if (probes.has(key)) { return probes.get(key); }
          const box = probeRoot();
          if (!svgBox) {
            svgBox = createSVG('svg');
            call(svgBox, 'setAttribute', 'style', 'display:none');
            call(box, 'append', svgBox);
          }
          const image = createSVG('image');
          if (width !== null) { call(image, 'setAttribute', 'width', width); }
          if (height !== null) { call(image, 'setAttribute', 'height', height); }
          const imageStyle = get(image, 'style');
          ['width', 'height'].forEach((size, index) => {
            if (values[index]) { imageStyle.setProperty(size, values[index]); }
          });
          call(svgBox, 'append', image);
          probes.set(key, image);
          return image;
        };
        const sized = [], svgSized = [], images = [];
        const pictures = new Map();
        const elements = call(document, 'querySelectorAll', 'img,input,image,source,[background],[style]');
        for (let n = 0; n < elements.length; n++) {
          const element = elements.item(n);
          const name = get(element, 'localName'), ns = get(element, 'namespaceURI');
          const style = call(element, 'hasAttribute', 'style') ? get(element, 'style') : null;
          const isImg = ns === HTML && name === 'img';
          const isInput = ns === HTML && name === 'input' && get(element, 'type') === 'image';
          const isSVG = ns === SVG && name === 'image';
          if (isImg || isInput || isSVG) {
            let urls, set = '';
            if (isSVG) {
              const href = attribute(element, 'href') ?? call(element, 'getAttributeNS', XLINK, 'href');
              urls = [resolve(href)];
            } else {
              set = isImg ? (attribute(element, 'srcset') ?? '') : '';
              urls = [resolve(attribute(element, 'src'))].concat(candidates(set).map(([url]) => resolve(url)));
            }
            const parent = get(element, 'parentNode');
            const sources = isImg && parent && get(parent, 'localName') === 'picture' ? (pictures.get(parent) ?? []) : [];
            const reference = { kind: 'image', urls, hidden: false, width: null, height: null, sources };
            references.push(reference);
            images.push([reference, element]);
            if (isSVG) {
              svgSized.push([reference, element, svgProbe(element, style)]);
            } else {
              sized.push([reference, probe(element, style)]);
            }
            apply.push((answer) => {
              if (answer.pixel) {
                for (const kept of ['src', 'srcset', 'href']) { call(element, 'removeAttribute', kept); }
                call(element, 'removeAttributeNS', XLINK, 'href');
                if (!isSVG) { call(element, 'setAttribute', 'alt', ''); }
                return;
              }
              const [first, ...rest] = answer.tokens;
              // The ratio is a fallback until WebKit has the previously cached image's own dimensions.
              // Leave a sender ratio alone, and let WebKit choose responsive sources and their sizes.
              if (isImg && !set && (!parent || get(parent, 'localName') !== 'picture') && answer.ratio) {
                // Use the actual layout here, where sender stylesheets apply. Pixel checks use the shadow probes.
                const layout = computed(element);
                if (parseFloat(layout.getPropertyValue('width')) > 1
                    && layout.getPropertyValue('aspect-ratio') === 'auto') {
                  get(element, 'style').setProperty('aspect-ratio', 'auto ' + answer.ratio);
                }
              }
              if (first) { call(element, 'setAttribute', isSVG ? 'href' : 'src', scheme + first); }
              if (set && rest.some((token) => token)) { call(element, 'setAttribute', 'srcset', srcset(set, rest)); }
            });
          } else if (ns === HTML && name === 'source') {
            const parent = get(element, 'parentNode');
            if (parent && get(parent, 'localName') === 'picture') {
              const set = attribute(element, 'srcset') ?? '';
              if (!pictures.has(parent)) { pictures.set(parent, []); }
              pictures.get(parent).push(references.length);
              const reference = { kind: 'source', urls: candidates(set).map(([url]) => resolve(url)),
                width: null, height: null };
              references.push(reference);
              sized.push([reference, probe(element, null)]);
              apply.push((answer) => {
                if (answer.tokens.some((token) => token)) {
                  call(element, 'setAttribute', 'srcset', srcset(set, answer.tokens));
                }
              });
            }
          }
          const background = attribute(element, 'background');
          if (background !== null) {
            references.push({ kind: 'url', urls: [resolve(background)] });
            apply.push((answer) => {
              if (answer.tokens[0]) { call(element, 'setAttribute', 'background', scheme + answer.tokens[0]); }
            });
          }
          if (style) { styleReference(style); }
        }
        const rules = (list) => {
          for (let i = 0; i < list.length; i++) {
            const rule = list.item(i);
            if (rule instanceof CSSFontFaceRule || rule instanceof CSSImportRule) { continue; }
            if (rule.style) { styleReference(rule.style); }
            if (rule.cssRules) { rules(rule.cssRules); }
          }
        };
        const sheets = get(document, 'styleSheets');
        for (let i = 0; i < sheets.length; i++) {
          let list = null;
          try { list = sheets.item(i).cssRules; } catch (error) { list = null; }
          if (list) { rules(list); }
        }
        // Hidden, as WebKit computed the image's own style, from its inline style, its presentation attributes or
        // a rule naming it: `display` and `opacity` aren't inherited, and `visibility` counts where it differs
        // from its parent's or the image's own inline style or attribute declares it, so an ancestor's style alone
        // doesn't count. Read once every probe is in place, so the style is worked out once.
        const computed = (element) => getComputedStyle(element);
        const hiding = (value) => value === 'hidden' || value === 'collapse';
        for (const [reference, element] of images) {
          const own = computed(element);
          const visibility = own.getPropertyValue('visibility');
          const parent = get(element, 'parentElement');
          const inherited = parent ? computed(parent).getPropertyValue('visibility') : 'visible';
          const declared = get(element, 'style');
          const stated = hiding(declared ? declared.getPropertyValue('visibility').trim().toLowerCase() : '')
            || hiding(String(call(element, 'getAttribute', 'visibility')).trim().toLowerCase());
          reference.hidden = call(element, 'hasAttribute', 'hidden') || own.getPropertyValue('display') === 'none'
            || (hiding(visibility) && (visibility !== inherited || stated))
            || parseFloat(own.getPropertyValue('opacity')) === 0;
        }
        // An <svg> <image>'s declared size is the size WebKit lays it out at, where its probe shows it declares one.
        for (const [reference, element, image] of svgSized) {
          if (!image) { continue; }
          const declared = computed(image), laid = computed(element);
          const read = (size) => {
            if (declared.getPropertyValue(size) === 'auto') { return null; }
            const value = parseFloat(laid.getPropertyValue(size));
            return Number.isFinite(value) ? value : null;
          };
          reference.width = read('width');
          reference.height = read('height');
        }
        for (const [reference, pair] of sized) {
          if (!pair) { continue; }
          const [a, b] = pair.map((image) => getComputedStyle(image));
          const read = (size) => {
            const first = parseFloat(a.getPropertyValue(size)), second = parseFloat(b.getPropertyValue(size));
            return Number.isFinite(first) && Math.abs(first - second) < 0.01 ? first : null;
          };
          reference.width = read('width');
          reference.height = read('height');
        }
        if (probeHost) { call(probeHost, 'remove'); }
        try {
          if (references.length === 0) { return; }
          const answers = await handler.postMessage(references);
          if (Array.isArray(answers)) {
            apply.forEach((step, index) => { if (answers[index]) { step(answers[index]); } });
          }
          // Style and layout now, so the images the answer let through are asked for before the hold ends.
          if (root) { get(root, 'scrollHeight'); }
        } finally {
          handler.postMessage({ done: true });
          call(hold, 'remove');
        }
        """#
}
