import SwiftUI
import Testing
import UIKit

/// The host's one key window and first responder, which `ComposeViewTests` and `RecipientAvatarTests`' sheet test hold
/// across `await`s. `.serialized` orders only a suite's own tests, so with parallel testing on they could take the
/// cursor from each other: each takes its turn here first, and gives it back once its window is down.
@MainActor
enum KeyWindowTurn {
    private static var taken = false
    private static var waiting: [CheckedContinuation<Void, Never>] = []
    static func take() async {
        guard taken else { taken = true; return }
        await withCheckedContinuation { waiting.append($0) }
    }
    static func give() {
        if waiting.isEmpty { taken = false } else { waiting.removeFirst().resume() }
    }
}

/// Renders `view` once, in a window of its own in the test host's scene, and takes the window down again: each
/// view's body runs, and so does every body under it, with its state and environment installed. A test that reads
/// `.body` itself runs that one body only, outside any view, and SwiftUI then records a runtime warning for each
/// `@State` and `@Environment` the body reads, which `scripts/test-ios` fails the run on (decision 0065).
@MainActor
func render(_ view: some View) throws {
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
    window.rootViewController = UIHostingController(rootView: view)
    window.isHidden = false
    window.layoutIfNeeded()
    window.isHidden = true
    window.rootViewController = nil
}

/// What `read` finds of each accessibility element of `view` on screen, in reading order. SwiftUI makes them only while
/// something asks for them, such as VoiceOver, so this turns on what UI tests turn on, meanwhile.
@MainActor
func accessibilityElements<Element>(of view: some View, _ read: (NSObject) -> Element) throws -> [Element] {
    let library = try #require(dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW))
    let get = unsafeBitCast(
        try #require(dlsym(library, "_AXSAutomationEnabled")), to: (@convention(c) () -> Int32).self)
    let set = unsafeBitCast(
        try #require(dlsym(library, "_AXSSetAutomationEnabled")), to: (@convention(c) (Int32) -> Void).self)
    let wasOn = get()
    set(1)
    defer { set(wasOn) }
    let host = try ImageHost()
    defer { host.close() }
    let controller = UIHostingController(rootView: view)
    host.window.rootViewController = controller
    host.window.layoutIfNeeded()
    func elements(of object: NSObject) -> [NSObject] {
        if object.accessibilityElementsHidden { return [] }
        if object.isAccessibilityElement { return [object] }
        let children = object.accessibilityElements?.compactMap { $0 as? NSObject }
            ?? (object as? UIView)?.subviews ?? []
        return children.flatMap(elements)
    }
    return elements(of: controller.view).map(read)
}
