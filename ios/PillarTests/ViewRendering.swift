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
