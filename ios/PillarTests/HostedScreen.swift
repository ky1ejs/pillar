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

    /// Checks `condition` every tenth of a second until it holds or `seconds` have passed on the clock, and fails
    /// with `what` and what the window shows if it never holds. The limit is in time, not in checks, and generous
    /// (CI's runners can be loaded far past their cores): a condition that holds at once returns at once.
    func until(_ what: String, within seconds: Int = 30, _ condition: () -> Bool) async throws {
        try await until(what, within: seconds) { () async -> Bool in condition() }
    }

    /// The same for a condition that waits, such as a web view's script.
    func until(_ what: String, within seconds: Int = 30, _ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        let holds = await condition()
        try #require(holds, "Never, in \(seconds) s: \(what). The window shows: \(onScreen)")
    }

    /// What the window shows, for a failure's message: its size and its scene's, the navigation stack's titles, and
    /// each identified element with its label.
    var onScreen: String {
        let scene = window.windowScene.map { "\($0.effectiveGeometry.coordinateSpace.bounds.size)" } ?? "none"
        let titles = Self.navigationController(in: window.rootViewController)?.viewControllers
            .map { $0.navigationItem.title ?? "untitled" } ?? []
        let elements = Self.tree(window).compactMap { node -> String? in
            let id = Self.identifier(of: node)
            guard !id.isEmpty || node.isAccessibilityElement else { return nil }
            return "\(id.isEmpty ? "-" : id) \"\((node.accessibilityLabel ?? "").prefix(40))\""
        }
        return "window \(window.frame.size), scene \(scene), navigation \(titles); \(elements.joined(separator: "; "))"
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

    /// Goes back to the screen titled `title` with the navigation bar's back button: once the shown bar has its back
    /// button on screen, for the bar's back item, which is the screen under the top one, titled `title`, this taps it
    /// and waits until that screen is on top.
    ///
    /// The button is found as the UI tests found it, by UIKit's identifier `BackButton`, whatever its traits, or as a
    /// button labelled `title`. How UIKit makes it accessible differs by iOS release and device: on iOS 27.0's iPhone 18
    /// Pro it is one element, a button labelled the title, with the identifier; on CI's iPhone Duo with iOS 27.1 the
    /// node with the identifier has no label (job 162680187619), and "Back" is on the elements inside it, so it is a
    /// container, not an element with the button trait. Neither answers `accessibilityActivate()`. So the tap is the
    /// window's hit test at the node's middle, which skips hidden and transparent views, to the bar's control there
    /// (UIKit's `_UIButtonBarButton` on iPhone 18 Pro), whose action runs. If no control in the bar is hit, the
    /// navigation controller pops, as that control does.
    func back(to title: String) async throws {
        let navigation = try #require(
            Self.navigationController(in: window.rootViewController), "No navigation stack. The window shows: \(onScreen)")
        let bar = navigation.navigationBar
        var button = CGRect.null
        try await until("the shown navigation bar has its back button on screen") {
            let barFrame = bar.convert(bar.bounds, to: nil)
            button = Self.tree(window).lazy.filter {
                Self.identifier(of: $0) == "BackButton"
                    || ($0.isAccessibilityElement && $0.accessibilityTraits.contains(.button)
                        && $0.accessibilityLabel == title)
            }.map(\.accessibilityFrame).first { !$0.isEmpty && barFrame.contains(CGPoint(x: $0.midX, y: $0.midY)) } ?? .null
            return !button.isNull && !navigation.isNavigationBarHidden && !bar.isHidden && bar.alpha > 0
        }
        let top = try #require(navigation.topViewController, "Nothing on the navigation stack")
        let below = try #require(navigation.viewControllers.dropLast().last, "Nothing under \(top) to go back to")
        try #require(below.navigationItem.title == title,
                     "The screen to go back to is \(below.navigationItem.title ?? "untitled"), not \(title)")
        try #require(!top.navigationItem.hidesBackButton, "The top screen hides its back button")
        try #require(navigation.navigationBar.backItem === below.navigationItem,
                     "The navigation bar's back item isn't the screen titled \(title)")
        var hit = window.hitTest(CGPoint(x: button.midX, y: button.midY), with: nil)
        while let view = hit, !(view is UIControl) { hit = view.superview }
        if let control = hit as? UIControl, control.isDescendant(of: bar) {
            control.sendActions(for: .primaryActionTriggered)
        } else {
            try #require(navigation.popViewController(animated: false) === top, "The navigation controller didn't pop")
        }
        try await until("the screen titled \(title) is on top") {
            navigation.topViewController === below && navigation.navigationBar.topItem === below.navigationItem
        }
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
