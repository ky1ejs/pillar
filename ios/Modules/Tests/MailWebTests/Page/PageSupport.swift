import ImageIO
import PillarSync
import SwiftUI
import Testing
import UniformTypeIdentifiers
import WebKit
@testable import MailWeb

// What the tests of a mail's page share. This folder holds the tests that load a mail in WebKit. They run on both
// platforms' WebKit: on the Mac's in scripts/test-modules, and on the iPhone's in PillarTests, which compiles the folder too
// (ios/project.yml). So each name here is one the app's tests don't have.

/// A made-up 160 by 48 PNG, the fake Gmail's newsletter logo.
let logoPNG = FakeGmailServer.logo

extension TrackerHosts {
    /// A list of these hosts, read as the file is.
    init(_ hosts: [String]) { self.init(text: hosts.joined(separator: "\n")) }
}

#if os(iOS)
/// A window of its own in the test host's scene, as wide as a phone, for web views to load in.
@MainActor
final class ImageHost {
    let window: UIWindow

    init() throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        window.isHidden = false
    }

    func show(_ view: UIView) {
        view.frame = CGRect(x: 0, y: 0, width: 390, height: max(view.frame.height, 1))
        window.rootViewController?.view.addSubview(view)
    }

    func close() {
        window.isHidden = true
        window.rootViewController = nil
    }
}
#else
/// A borderless window of its own, as wide as a phone, for web views to load in. The module's tests have no app, so this
/// makes the process one first.
@MainActor
final class ImageHost {
    let window: NSWindow

    init() throws {
        _ = NSApplication.shared
        window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 390, height: 844), styleMask: [.borderless],
                          backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.orderFrontRegardless()
    }

    func show(_ view: NSView) {
        view.frame = CGRect(x: 0, y: 0, width: 390, height: max(view.frame.height, 1))
        window.contentView?.addSubview(view)
    }

    func close() {
        window.orderOut(nil)
        window.contentView = nil
    }
}
#endif

/// A PNG of one colour, `width` by `height` pixels.
func solidPNG(width: Int, height: Int, color: CGColor = CGColor(red: 0.5, green: 0.5, blue: 0.5, alpha: 1)) throws -> Data {
    let context = try #require(CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(color)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let data = NSMutableData()
    let file = try #require(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(file, try #require(context.makeImage()), nil)
    try #require(CGImageDestinationFinalize(file))
    return data as Data
}

extension MailWebPage {
    /// Runs the app's own JavaScript in its own world and returns the result as text.
    @discardableResult
    func run(_ script: String) async throws -> String {
        let value = try await webView.evaluateJavaScript(script, in: nil, contentWorld: .defaultClient)
        return value as? String ?? String(describing: value)
    }

    /// The natural size of image `id`, as `<width>x<height>`: `0x0` for an image that hasn't loaded.
    func size(of id: String) async throws -> String {
        try await run("""
            (() => { const i = document.getElementById('\(id)'); return i ? i.naturalWidth + 'x' + i.naturalHeight : 'none'; })()
            """)
    }

    func logoSize() async throws -> String { try await size(of: "logo") }

    /// The text of the fixture's `t` paragraph.
    func text() async throws -> String {
        try await run("String(document.getElementById('t') && document.getElementById('t').textContent)")
    }

    /// Whether the fixture's `t` paragraph reads `text` within about 10 seconds.
    func showsText(_ expected: String) async -> Bool {
        await waitUntil { (try? await self.text()) == expected }
    }
}

/// Whether `condition` holds within 30 seconds, checked every hundredth of a second, so it returns as soon as it does.
@MainActor
func waitUntil(_ condition: () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(30)
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return await condition()
}
