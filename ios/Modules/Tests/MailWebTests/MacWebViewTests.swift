import AppKit
import PillarSync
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

        try scroll(page.webView, across: 0, down: -50)
        #expect(around.wheels == [-50])

        let pageDown: NSEvent.SpecialKey = .pageDown, left: NSEvent.SpecialKey = .leftArrow
        page.webView.keyDown(with: try key(pageDown))
        #expect(around.keys == [pageDown])
        // Space goes down a page, and with Shift up.
        for modifiers in [[], .shift] as [NSEvent.ModifierFlags] {
            page.webView.keyDown(with: try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0, context: nil,
                characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49)))
        }
        #expect(around.keys == [pageDown, nil, nil])
        // Shift extends the selection, and an arrow sideways moves in it.
        page.webView.keyDown(with: try key(pageDown, .shift))
        page.webView.keyDown(with: try key(left))
        // A key the page doesn't use comes back from it later, if at all: a round trip to the page, and it hasn't.
        _ = try await page.run("''")
        #expect(around.keys == [pageDown, nil, nil])
    }

    /// A box in the mail that scrolls sideways, as around a wide table, does so with the wheel and the trackpad. A gesture
    /// stays with the side it began for, slanted the other way and through its momentum.
    @Test func aBoxInTheMailScrollsSideways() async throws {
        let host = try ImageHost()
        defer { host.close() }
        let around = Around(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        host.window.contentView?.addSubview(around)
        let page = MailWebPage(open: { _ in })
        page.webView.frame = around.bounds
        around.addSubview(page.webView)
        try await page.load("<div id='box' style='overflow-x:auto'><p style='width:3000px;height:500px'>Wide</p></div>")
        func moved() async throws -> Int {
            try #require(Int(try await page.run("String(document.getElementById('box').scrollLeft)")))
        }
        // WebKit scrolls nothing until it has drawn the page, and nothing says when it has: a mouse's wheel, turned till then.
        #expect(await waitUntil {
            try? scroll(page.webView, across: -50, down: 0)
            return (try? await moved()) ?? 0 > 0
        })
        around.wheels = []
        // Began, changed, ended, then momentum.
        let gesture: [(Int32, Int32, Int64, Int64)] = [(0, -1, 1, 0), (-50, -20, 2, 0), (0, 0, 4, 0), (-50, -60, 0, 2)]
        for (x, y, phase, momentum) in gesture {
            try scroll(page.webView, across: x, down: y, phase: phase, momentum: momentum)
        }
        #expect(around.wheels.isEmpty)
        for (x, y, phase, momentum) in gesture {
            try scroll(page.webView, across: y, down: x, phase: phase, momentum: momentum)
        }
        page.webView.frame.origin.y = 400 // The pointer is now below the box.
        try scroll(page.webView, across: -50, down: 0)
        #expect(around.wheels == [0, -50, 0, -50, 0])
    }

    /// A box that scrolls down by itself is opened to its full height, since the thread takes every scroll up or down: one with a
    /// `max-height`, one with a `height`, one cut off only once its image is in, and one that scrolls sideways too. The view is
    /// as tall as all of them. A box that cuts nothing off keeps its height, and one that hides its overflow keeps hiding it.
    @Test func aBoxThatScrollsDownIsOpened() async throws {
        let host = try ImageHost()
        defer { host.close() }
        let images = MailImages(
            messageID: InlineFixture.messageID, parts: InlineFixture.parts,
            cache: FakeAttachmentCache(bytes: [InlineFixture.messageID: ["2": try solidPNG(width: 100, height: 300)]]))
        let page = MailWebPage(open: { _ in }, images: images)
        host.show(page.webView)
        let tall = "<p style='margin:0;height:900px'>Tall</p>"
        try await page.load("""
            <body style='margin:0'>
            <div id='hidden' style='height:200px;overflow:hidden'>\(tall)</div>
            <div id='most' style='max-height:200px;overflow:auto'>\(tall)</div>
            <div id='fixed' style='height:200px!important;overflow-y:scroll'>\(tall)</div>
            <div id='image' style='height:200px;overflow:auto'><img style='display:block' src='cid:\(InlineFixture.contentID)'></div>
            <div id='wide' style='max-height:200px;overflow:auto'><p style='margin:0;width:3000px;height:900px'>Wide</p></div>
            <div id='short' style='height:200px;overflow:auto'>Short</div>
            """)
        let heights = "JSON.stringify(Array.from(document.querySelectorAll('div')).map((box) => box.clientHeight))"
        #expect(await waitUntil { (try? await page.run(heights)) == "[200,900,900,300,900,200]" })
        #expect(try await page.run(heights) == "[200,900,900,300,900,200]")
        #expect(await waitUntil { (3400...3401).contains(page.height ?? 0) }, "\(page.height ?? 0)")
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

    /// A scroll of `across` and `down` points, with Core Graphics' numbers for its phases. None has 0, as a mouse's wheel.
    private func scroll(
        _ webView: WKWebView, across: Int32, down: Int32, phase: Int64 = 0, momentum: Int64 = 0
    ) throws {
        let event = try #require(CGEvent(
            scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: down, wheel2: across, wheel3: 0))
        // 600 points up the screen, in Core Graphics' coordinates, which start at its top.
        event.location = CGPoint(x: 100, y: CGDisplayBounds(CGMainDisplayID()).height - 600)
        event.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
        event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentum)
        webView.scrollWheel(with: try #require(NSEvent(cgEvent: event)))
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
