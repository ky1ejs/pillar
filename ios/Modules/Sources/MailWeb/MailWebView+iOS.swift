#if os(iOS)
import SwiftUI
import UIKit
import WebKit

// The iPhone's half of the mail web view. MailWebView+macOS.swift has the same names for the Mac.

extension MailWebRepresentable: UIViewRepresentable {
    func makeUIView(context: Context) -> WKWebView { makeWebView(context.coordinator) }

    func updateUIView(_ webView: WKWebView, context: Context) { update(context.coordinator) }

    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) { dismantle(coordinator) }
}

/// What `MailWebPage`, `MailHTML` and `KeptMailPages` take from the platform.
@MainActor
enum MailWebPlatform {
    /// What the system posts when the app should let go of memory.
    static let memoryWarning: Notification.Name? = UIApplication.didReceiveMemoryWarningNotification

    /// The app's tint in its light appearance. It is in the app's asset catalogue, not the module's: each app has its own.
    nonisolated static var tint: UIColor {
        (UIColor(named: "AccentColor") ?? .systemBlue).resolvedColor(with: UITraitCollection(userInterfaceStyle: .light))
    }

    /// A script of the platform's own, run before the others, or nil.
    static let pageScript: String? = nil

    static func makeWebView(frame: CGRect, configuration: WKWebViewConfiguration) -> WKWebView {
        configuration.dataDetectorTypes = []
        let webView = WKWebView(frame: frame, configuration: configuration)
        // The thread's scroll view scrolls; the mail is as tall as its content and never scrolls inside.
        webView.scrollView.isScrollEnabled = false
        webView.scrollView.bounces = false
        webView.scrollView.showsVerticalScrollIndicator = false
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.isOpaque = true
        webView.backgroundColor = .white
        webView.scrollView.backgroundColor = .white
        webView.overrideUserInterfaceStyle = .light
        return webView
    }

    /// Calls `onChange` each time WebKit may have laid the page out at a new width, until what it returns is let go.
    static func observeLayout(of webView: WKWebView, onChange: @escaping @MainActor @Sendable () -> Void) -> AnyObject {
        // A new content size is WebKit's sign it has laid the page out again, such as at a new width.
        webView.scrollView.observe(\.contentSize) { _, _ in
            MainActor.assumeIsolated { onChange() }
        }
    }

    static func setAccessibilityID(_ id: String, of webView: WKWebView) { webView.accessibilityIdentifier = id }
    static func noteWideBoxes(in _: WKWebView) async {}

    /// The reader's pinch zoom, or nil where there is none.
    static func readerZoom(of webView: WKWebView) -> CGFloat? { webView.scrollView.zoomScale }

    static func undoReaderZoom(of webView: WKWebView, to scale: CGFloat) {
        let scrollView = webView.scrollView
        guard scrollView.zoomScale != scale || scrollView.contentOffset != .zero else { return }
        scrollView.setZoomScale(scale, animated: false)
        scrollView.contentOffset = .zero
    }

    /// Whether `view` is in a screen its navigation controller has popped, and is still sliding away.
    static func isClosing(_ view: WKWebView) -> Bool {
        var screens: [UIViewController] = []
        var responder = view.next
        while let current = responder {
            if let navigation = current as? UINavigationController {
                return !screens.contains(where: navigation.viewControllers.contains)
            }
            if let screen = current as? UIViewController { screens.append(screen) }
            responder = current.next
        }
        return false
    }
}
#endif
