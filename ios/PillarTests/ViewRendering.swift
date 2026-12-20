import SwiftUI
import Testing
import UIKit

/// Renders `view` once, in a window of its own in the test host's scene, and takes the window down again: each
/// view's body runs, and so does every body under it, with its state and environment installed. A test that reads
/// `.body` itself runs that one body only, outside any view, and SwiftUI then records a runtime warning for each
/// `@State` and `@Environment` the body reads, which `scripts/test-ios` fails the run on (decision 0063).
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
