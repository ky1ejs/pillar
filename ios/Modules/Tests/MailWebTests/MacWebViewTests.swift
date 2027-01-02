import AppKit
import Testing
import WebKit
@testable import MailWeb

/// What the Mac's web view does that the iPhone's has no need to. ios/PillarMacTests/MailWebViewTests.swift has it in the app.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct MacWebViewTests {
    /// The wheel and the keys that scroll go on to the view around the mail. WebKit keeps every other key.
    @Test func whatScrollsGoesToTheViewAroundTheMail() async throws {
        let host = try ImageHost()
        defer { host.close() }
        let around = Around(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        host.window.contentView?.addSubview(around)
        let page = MailWebPage(open: { _ in })
        around.addSubview(page.webView)
        try await page.load("<p>Hello</p>")

        let wheel = try #require(CGEvent(
            scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -50, wheel2: 0, wheel3: 0))
        page.webView.scrollWheel(with: try #require(NSEvent(cgEvent: wheel)))
        #expect(around.wheels == [-50])

        let pageDown: NSEvent.SpecialKey = .pageDown, left: NSEvent.SpecialKey = .leftArrow
        page.webView.keyDown(with: try key(pageDown))
        #expect(around.keys == [pageDown])
        // Shift extends the selection, and an arrow sideways moves in it.
        page.webView.keyDown(with: try key(pageDown, .shift))
        page.webView.keyDown(with: try key(left))
        // A key the page doesn't use comes back from it later, if at all: a round trip to the page, and it hasn't.
        _ = try await page.run("''")
        #expect(around.keys == [pageDown])
    }

    /// The page's scroll bars never take width from it, even where macOS always shows them, as on a Mac with a mouse.
    @Test func thePageHasNoScrollBars() async throws {
        let host = try ImageHost()
        defer { host.close() }
        let page = MailWebPage(open: { _ in })
        host.show(page.webView)
        try await page.load("<style>html{scrollbar-width:auto!important}</style><p style='height:2000px'>Hello</p>")
        #expect(try await page.run("getComputedStyle(document.documentElement).scrollbarWidth") == "none")
        #expect(try await page.run("String(window.innerWidth - document.documentElement.clientWidth)") == "0")
    }

    private func key(_ key: NSEvent.SpecialKey, _ modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        let text = String(key.unicodeScalar)
        return try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers.union(.function), timestamp: 0, windowNumber: 0,
            context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: 0))
    }

    private final class Around: NSView {
        var wheels: [CGFloat] = []
        var keys: [NSEvent.SpecialKey?] = []
        override func scrollWheel(with event: NSEvent) { wheels.append(event.scrollingDeltaY) }
        override func keyDown(with event: NSEvent) { keys.append(event.specialKey) }
    }
}
