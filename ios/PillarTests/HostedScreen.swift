import SwiftUI
import Testing
import UIKit
import WebKit
@testable import Pillar

/// A view on screen in a window of its own in the test host's scene until `close()`, with its accessibility
/// elements made, as UI tests and VoiceOver have them made, and the app's mail redaction installed, as the app
/// installs it at its root. Elements are found by their accessibility identifiers, and a control is driven by
/// activating it, which runs its own action, as a tap does. Unlike `render(_:)`, which takes its window down at once,
/// this keeps the view installed, so its tasks, navigation and `onChange` handlers run as the test drives it.
@MainActor
final class HostedScreen {
    let window: UIWindow
    private let setAutomation: @convention(c) (Int32) -> Void
    private let automationWasOn: Int32

    init(_ view: some View) throws {
        // SwiftUI makes accessibility elements only while something asks for them: turn on what UI tests turn on.
        let library = try #require(dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW))
        let get = unsafeBitCast(
            try #require(dlsym(library, "_AXSAutomationEnabled")), to: (@convention(c) () -> Int32).self)
        setAutomation = unsafeBitCast(
            try #require(dlsym(library, "_AXSSetAutomationEnabled")), to: (@convention(c) (Int32) -> Void).self)
        automationWasOn = get()
        setAutomation(1)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = UIHostingController(rootView: view.installsMailRedaction())
        window.isHidden = false
        window.layoutIfNeeded()
    }

    func close() {
        window.isHidden = true
        window.rootViewController = nil
        setAutomation(automationWasOn)
    }

    /// Waits a tenth of a second at a time, for up to `seconds`, for `condition`, and fails with `what` if it never
    /// holds.
    func until(_ what: String, within seconds: Int = 10, _ condition: () -> Bool) async throws {
        for _ in 0..<(seconds * 10) where !condition() { try await Task.sleep(for: .milliseconds(100)) }
        try #require(condition(), "Never: \(what)")
    }

    /// The same for a condition that waits, such as a web view's script.
    func until(_ what: String, within seconds: Int = 10, _ condition: () async -> Bool) async throws {
        for _ in 0..<(seconds * 10) {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        let holds = await condition()
        try #require(holds, "Never: \(what)")
    }

    /// The accessibility elements with identifier `id`, in the window as it is now.
    func elements(_ id: String) -> [NSObject] {
        nodes(id).filter(\.isAccessibilityElement)
    }

    /// The accessibility elements and containers with identifier `id`, such as a thread's scroll view.
    func nodes(_ id: String) -> [NSObject] {
        Self.tree(window).filter { Self.identifier(of: $0) == id }
    }

    func shows(_ id: String) -> Bool { !nodes(id).isEmpty }

    func label(of id: String) -> String? { elements(id).first?.accessibilityLabel }

    /// Every accessibility element in the window, in reading order.
    var allElements: [NSObject] { Self.tree(window).filter(\.isAccessibilityElement) }

    /// Activates the control `id`, as a tap or VoiceOver's double-tap does: its own action runs.
    func tap(_ id: String) throws {
        let control = try #require(elements(id).first, "No \(id)")
        try #require(control.accessibilityActivate(), "\(id) didn't activate")
    }

    /// Goes back to the screen titled `title`, as the navigation bar's back button does: the bar's back element is
    /// there, labelled `title`, and its navigation controller pops. (The back element doesn't answer
    /// `accessibilityActivate()`, so the pop is the navigation controller's own.)
    func back(to title: String) throws {
        try #require(
            allElements.contains { $0.accessibilityTraits.contains(.button) && $0.accessibilityLabel == title },
            "No back button to \(title)")
        let navigation = try #require(Self.navigationController(in: window.rootViewController), "No navigation stack")
        try #require(navigation.popViewController(animated: false) != nil, "Nothing to go back from")
    }

    private static func navigationController(in controller: UIViewController?) -> UINavigationController? {
        guard let controller else { return nil }
        if let navigation = controller as? UINavigationController { return navigation }
        return controller.children.lazy.compactMap { navigationController(in: $0) }.first
    }

    /// The web view identified `id` (`MailWebView` gives its `WKWebView` the message body's identifier).
    func webView(_ id: String) -> WKWebView? {
        Self.views(in: window).lazy.compactMap { $0 as? WKWebView }.first { $0.accessibilityIdentifier == id }
    }

    /// Runs `script` in web view `id`'s page, in the app's own world, and returns the result as text, or nil if
    /// there is no such web view or the script fails.
    func run(_ script: String, in id: String) async -> String? {
        guard let webView = webView(id) else { return nil }
        let value = try? await webView.evaluateJavaScript(script, in: nil, contentWorld: .defaultClient)
        return value.map { $0 as? String ?? String(describing: $0) }
    }

    private static func views(in view: UIView) -> [UIView] {
        [view] + view.subviews.flatMap(views)
    }

    private static func tree(_ object: NSObject) -> [NSObject] {
        let children = object.accessibilityElements?.compactMap { $0 as? NSObject }
            ?? (object as? UIView)?.subviews ?? []
        return [object] + children.flatMap(tree)
    }

    /// SwiftUI's accessibility elements answer `accessibilityIdentifier` without declaring the protocol for it.
    static func identifier(of object: NSObject) -> String {
        guard object.responds(to: NSSelectorFromString("accessibilityIdentifier")) else { return "" }
        return object.value(forKey: "accessibilityIdentifier") as? String ?? ""
    }
}
