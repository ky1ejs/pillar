#if os(macOS)
import AppKit
import SwiftUI
import WebKit

// The Mac's half of the mail web view. MailWebView+iOS.swift has the same names for the iPhone.

extension MailWebRepresentable: NSViewRepresentable {
    func makeNSView(context: Context) -> WKWebView { makeWebView(context.coordinator) }

    func updateNSView(_ webView: WKWebView, context: Context) { update(context.coordinator) }

    static func dismantleNSView(_ webView: WKWebView, coordinator: Coordinator) { dismantle(coordinator) }
}

/// What `MailWebPage`, `MailHTML` and `KeptMailPages` take from the platform.
@MainActor
enum MailWebPlatform {
    /// macOS posts an app none: at most `KeptMailPages.limit` pages are kept.
    static let memoryWarning: Notification.Name? = nil

    /// The app's tint in its light appearance. It is in the app's asset catalogue, not the module's: each app has its own.
    nonisolated static var tint: NSColor {
        var tint = NSColor.systemBlue
        NSAppearance(named: .aqua)?.performAsCurrentDrawingAppearance {
            tint = (NSColor(named: "AccentColor") ?? .systemBlue).usingColorSpace(.sRGB) ?? .systemBlue
        }
        return tint
    }

    /// A script of the platform's own, run before the others, or nil.
    ///
    /// The page shows no scroll bars. Where macOS always shows them, as it does with a mouse, one would take 17 points of the
    /// page's width while the view is still shorter than its mail. The mail would be measured at that width, and the view left
    /// too tall. A sheet of the document's own, so the mail's markup stays as it is.
    ///
    /// A box that scrolls down by itself, such as a code block with a `max-height`, is opened to its full height, since the
    /// thread takes every scroll up or down and what is below its edge couldn't be reached. Its `height` goes only where it
    /// cuts the box's content off, which is looked at again once the images are in.
    static let pageScript: String? = """
        (() => {
          const sheet = new CSSStyleSheet();
          sheet.replaceSync('html{scrollbar-width:none!important}');
          Reflect.set(Document.prototype, 'adoptedStyleSheets', [sheet], document);
          const size = (node, key) => Reflect.get(Element.prototype, key, node);
          const openBoxes = () => {
            for (const node of Document.prototype.querySelectorAll.call(document, 'body *')) {
              if (!(node instanceof HTMLElement) || !/auto|scroll/.test(getComputedStyle(node).overflowY)) { continue; }
              const style = Reflect.get(HTMLElement.prototype, 'style', node);
              style.setProperty('max-height', 'none', 'important');
              if (size(node, 'scrollHeight') > size(node, 'clientHeight')) { style.setProperty('height', 'auto', 'important'); }
            }
          };
          openBoxes();
          addEventListener('load', openBoxes);
        })()
        """

    static func makeWebView(frame: CGRect, configuration: WKWebViewConfiguration) -> WKWebView {
        let webView = FullHeightWebView(frame: frame, configuration: configuration)
        // A mail's page is always light, as on the iPhone.
        webView.appearance = NSAppearance(named: .aqua)
        webView.underPageBackgroundColor = .white
        // A force click on a link would load the sender's page in a popover, past `MailNavigation`.
        webView.allowsLinkPreview = false
        return webView
    }

    /// Calls `onChange` each time WebKit may have laid the page out at a new width, until what it returns is let go.
    static func observeLayout(of webView: WKWebView, onChange: @escaping @MainActor @Sendable () -> Void) -> AnyObject {
        FrameObservation(of: webView, onChange: onChange)
    }

    static func setAccessibilityID(_ id: String, of webView: WKWebView) { webView.setAccessibilityIdentifier(id) }

    /// None: a Mac's web view has no pinch zoom unless it is turned on.
    static func readerZoom(of _: WKWebView) -> CGFloat? { nil }

    static func undoReaderZoom(of _: WKWebView, to _: CGFloat) {}

    /// Once a page is measured, tells its view where a box scrolls sideways, as around a wide table.
    static func noteWideBoxes(in webView: WKWebView) async {
        let boxes = try? await webView.evaluateJavaScript("""
            Array.from(Document.prototype.querySelectorAll.call(document, '*')).filter((node) =>
              /auto|scroll/.test(getComputedStyle(node).overflowX) && Reflect.get(Element.prototype, 'scrollWidth', node)
              > Reflect.get(Element.prototype, 'clientWidth', node)).map((node) => Element.prototype.getBoundingClientRect.call(node))
              .map((box) => [box.x, box.y, box.width, box.height].map((side) => side * \(webView.pageZoom)))
            """, in: nil, contentWorld: .defaultClient) as? [[Double]]
        (webView as? FullHeightWebView)?.wideBoxes = boxes?.map { CGRect(x: $0[0], y: $0[1], width: $0[2], height: $0[3]) } ?? []
    }

    /// Never: the Mac has no thread that slides away.
    static func isClosing(_: WKWebView) -> Bool { false }
}

/// A web view as tall as its mail, in the app's scroll view, which does the scrolling. WebKit would take every wheel event
/// and every key that scrolls for the page, which has nothing to scroll.
private final class FullHeightWebView: WKWebView {
    private static let scrollKeys: [NSEvent.SpecialKey] = [.pageUp, .pageDown, .home, .end, .upArrow, .downArrow]

    /// Whether the scroll under way began sideways.
    private var isSideways: Bool?, held: [NSEvent] = []
    fileprivate var wideBoxes: [CGRect] = []

    /// Sideways, the page has something to scroll: a wide table in a box of its own. A trackpad's gesture stays with the
    /// side it began for, whatever its slant and through its momentum. Each turn of a mouse's wheel is its own: it has no phase.
    /// Over such a box a gesture's first points may lean the wrong way, so its events are held until it has gone 10 points.
    override func scrollWheel(with event: NSEvent) {
        if event.phase == .began || (event.phase.isEmpty && event.momentumPhase.isEmpty) {
            (isSideways, held) = (wideBoxes.contains { $0.contains(convert(event.locationInWindow, from: nil)) } ? nil : false, [])
        }
        held.append(event)
        let x = abs(held.reduce(0) { $0 + $1.scrollingDeltaX }), y = abs(held.reduce(0) { $0 + $1.scrollingDeltaY })
        if x + y >= 10 || event.phase.isDisjoint(with: [.began, .changed]) { isSideways = isSideways ?? (x > 2 * y) }
        guard let isSideways else { return }
        for event in held { if isSideways { super.scrollWheel(with: event) } else { nextResponder?.scrollWheel(with: event) } }
        held = []
    }

    override func keyDown(with event: NSEvent) {
        // With a modifier, such as Shift, they extend the selection. Shift-Space scrolls too, up where Space goes down.
        let modifiers = event.modifierFlags.intersection([.shift, .control, .option, .command])
        let scrolls = event.specialKey.map { modifiers.isEmpty && Self.scrollKeys.contains($0) }
            ?? (modifiers.isSubset(of: .shift) && event.charactersIgnoringModifiers == " ")
        if scrolls {
            nextResponder?.keyDown(with: event)
        } else {
            super.keyDown(with: event)
        }
    }

    /// WebKit's items that a mail has no use for: they do nothing here, or fetch something past the app's rules.
    private static let droppedItems: Set<String> = [
        "WKMenuItemIdentifierCopyLinkWithHighlight", "WKMenuItemIdentifierDownloadImage",
        "WKMenuItemIdentifierDownloadLinkedFile", "WKMenuItemIdentifierOpenImageInNewWindow",
        "WKMenuItemIdentifierOpenLinkInNewWindow", "WKMenuItemIdentifierReload",
    ]

    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        super.willOpenMenu(menu, with: event)
        menu.items.removeAll { Self.droppedItems.contains($0.identifier?.rawValue ?? "") }
        if menu.items.allSatisfy(\.isSeparatorItem) { menu.removeAllItems() }
    }
}

/// Watches a view's frame for its page, which stands in for the content size macOS's web view doesn't give, and stops
/// watching when the page lets it go, as the iPhone's `NSKeyValueObservation` does. Notification center keeps a block's
/// registration until it is removed, so dropping the token alone would leave one behind for each page.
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
