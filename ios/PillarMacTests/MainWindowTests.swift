import AccountFeature
import AppKit
import Foundation
import PillarSync
import SwiftUI
import Testing
@testable import PillarMac

@MainActor
struct MainWindowTests {
    /// The sign-in screen, drawn to an image in each appearance. An empty view, or one whose mark or background is missing,
    /// fails: the pillar box's red has to be above the middle and the background at the corner.
    @Test(arguments: [
        (NSAppearance.Name.aqua, 0xF6F1E7),
        (NSAppearance.Name.darkAqua, 0x121317),
    ])
    func theSignInScreenShowsTheBrandMark(appearance: NSAppearance.Name, background: Int) throws {
        let image = try draw(Self.signIn, size: CGSize(width: 1100, height: 720), appearance: appearance)
        let corner = try colour(of: image, x: 4, y: 4)
        #expect(distance(corner, background) < 0.05, "the corner is \(corner)")
        // The middle of the pillar box's column: its body is the only red there.
        let column = try (0..<image.pixelsHigh / 2).map { try colour(of: image, x: image.pixelsWide / 2, y: $0) }
        #expect(column.filter { distance($0, 0xC41E2A) < 0.1 }.count > 40)
    }

    private static let signIn = SignInView(state: .signedOut(nil)) {}

    /// A window has its display's colour space, so a capture mustn't depend on the window's.
    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua])
    func aCaptureIsTheSameInAnyColourSpace(appearance: NSAppearance.Name) throws {
        let images = try [NSColorSpace.sRGB, .displayP3, .adobeRGB1998].map {
            try draw(
                Self.signIn, size: CGSize(width: 1100, height: 720), appearance: appearance, windowSpace: $0
            )
        }
        #expect(images.allSatisfy { $0.pixelsWide == 2200 && $0.pixelsHigh == 1440 })
        let pngs = images.map { $0.representation(using: .png, properties: [:]) }
        #expect(pngs[0] != nil && pngs.allSatisfy { $0 == pngs[0] })
    }

    /// A window has its display's scale too, unless `CaptureWindow` overrides it. A display has only one of these scales,
    /// so without the override this fails whichever display the Mac has.
    @Test(arguments: [1, 2, 3] as [CGFloat])
    func aCaptureHasItsOwnScale(scale: CGFloat) throws {
        var drawnAt: CGFloat?
        let view = ScaleReader { drawnAt = $0 }
        let image = try draw(view, size: CGSize(width: 10, height: 10), appearance: .aqua, scale: scale)
        #expect(drawnAt == scale)
        #expect(image.pixelsWide == Int(10 * scale))
    }

    /// The pixel's red, green and blue in sRGB, from 0 to 1. They are the image's own values: `colorAt` gives the same
    /// ones but labels them Generic RGB, so converting its colour to sRGB changes them.
    private func colour(of image: NSBitmapImageRep, x: Int, y: Int) throws -> [Double] {
        try #require(image.colorSpace == .sRGB && image.bitsPerSample == 8 && image.samplesPerPixel == 4)
        var samples = [Int](repeating: 0, count: 4)
        image.getPixel(&samples, atX: x, y: y)
        return samples.prefix(3).map { Double($0) / 255 }
    }

    /// How far apart two colours are in the component that differs most, from 0 to 1. `hex` is 0xRRGGBB.
    private func distance(_ colour: [Double], _ hex: Int) -> Double {
        zip(colour, [16, 8, 0]).map { abs($0 - Double((hex >> $1) & 0xFF) / 255) }.max() ?? 1
    }
}

/// Reports the scale SwiftUI draws it at.
private struct ScaleReader: View {
    @Environment(\.displayScale) private var scale
    let report: (CGFloat) -> Void

    var body: some View {
        let _ = report(scale)
        Color.clear
    }
}

/// The app that hosts these tests, with the window it opened itself. In `MacRootTests`, whose tests run one at a time: each of
/// these changes that window.
extension MacRootTests {
    /// The app that hosts these tests, as it opens: one window, and Settings from its menu or with Command-comma.
    @Test func theAppOpensOneWindowAndItsSettings() async throws {
        func shown() -> [NSWindow] { NSApp.windows.filter(\.isVisible) }
        // The host app may still be opening it when the first test starts.
        try await eventually { !shown().isEmpty }
        #expect(shown().map(\.title) == ["Pillar"])

        let menu = try #require(NSApp.mainMenu?.item(at: 0)?.submenu)
        let item = try #require(menu.items.firstIndex { $0.keyEquivalent == "," })
        #expect(menu.items[item].keyEquivalentModifierMask == .command)
        menu.performActionForItem(at: item)

        try await eventually(seen: { "The windows are \(shown().map(\.title))." }) { shown().count == 2 }
        let settings = try #require(shown().first { $0.title != "Pillar" })
        #expect(settings.contentLayoutRect.size == CGSize(width: 480, height: 300))
        // While Settings is open, a closed main window comes back by a click on the Dock icon, and from the Window menu.
        for byTheDock in [true, false] {
            try #require(shown().first { $0 != settings }).performClose(nil)
            try await eventually { shown() == [settings] }
            if byTheDock { _ = NSApp.delegate?.applicationShouldHandleReopen?(NSApp, hasVisibleWindows: true) }
            if !byTheDock { NSApp.windowsMenu.map { $0.performActionForItem(at: $0.indexOfItem(withTitle: "Main Window")) } }
            try await eventually { shown().count == 2 }
        }
        settings.close()
        try await eventually { shown().map(\.title) == ["Pillar"] }
    }

    /// The Message menu's items, as the app shows them while its window is in front: what is selected there says what they do.
    @Test func theMessageMenuActsOnTheWindowInFront() async throws {
        defer { cleanUp() }
        FakeGmailServer.serve(.fixture)
        try await eventually { NSApp.windows.contains { $0.identifier?.rawValue == "main" && $0.isVisible } }
        let opened = try #require(NSApp.windows.first { $0.identifier?.rawValue == "main" })
        let window = TestWindow(opened: opened)
        try await eventually { try window.pressReturn() }
        try await eventually { window.lists.contains(Self.fixture.count) }
        let list = try #require(window.tables.last)
        let front = InFront(opened)
        defer { front.end() }
        opened.makeFirstResponder(list)
        let menu = try #require(NSApp.mainMenu?.item(withTitle: "Message")?.submenu)
        func items() -> [String] {
            // What AppKit does as the menu opens.
            menu.delegate?.menuNeedsUpdate?(menu)
            menu.update()
            return menu.items.filter { !$0.isSeparatorItem }.map { ($0.isEnabled ? "" : "no ") + $0.title }
        }
        func shows(_ expected: [String]) async throws {
            try await eventually(seen: { "The menu has \(items())." }) { items() == expected }
        }
        let off = ["no Mark as Read", "no Archive", "no Move to Trash"]
        try await shows(off)

        // Left open while the conversation is marked read, it still marks read.
        list.selectRowIndexes([0], byExtendingSelection: false)
        try await shows(["Mark as Read", "Archive", "Move to Trash"])
        try await eventually { window.pressInToolbar("Mark as Read") }
        try await eventually { window.toolbar.contains { $0 == ("Mark as Unread", true) } }
        menu.performActionForItem(at: 0)
        try await Task.sleep(for: .milliseconds(100))
        #expect(window.toolbar.contains { $0 == ("Mark as Unread", true) })
        // The shortcut goes by what is there now, though the menu still says Mark as Read.
        try await window.press(32, [.maskCommand, .maskShift])
        try await eventually { window.toolbar.contains { $0 == ("Mark as Read", true) } }

        // Mark as Unread, Shift-Command-U.
        list.selectRowIndexes([1], byExtendingSelection: false)
        try await shows(["Mark as Unread", "Archive", "Move to Trash"])
        #expect(try NSApp.mainMenu?.performKeyEquivalent(with: keyDown(32, [.maskCommand, .maskShift])) == true)
        try await shows(["Mark as Read", "Archive", "Move to Trash"])

        // Archive, Control-Command-A, on three.
        list.selectRowIndexes([0, 1, 2], byExtendingSelection: false)
        #expect(try NSApp.mainMenu?.performKeyEquivalent(with: keyDown(0, [.maskCommand, .maskControl])) == true)
        try await eventually { list.numberOfRows == 2 && list.selectedRowIndexes == [0] }
        try await shows(["Mark as Unread", "Archive", "Move to Trash"])

        // With Settings in front there is no inbox to act on.
        let app = try #require(NSApp.mainMenu?.item(at: 0)?.submenu)
        app.performActionForItem(at: try #require(app.items.firstIndex { $0.keyEquivalent == "," }))
        try await eventually { NSApp.windows.filter(\.isVisible).count == 2 }
        let settings = try #require(NSApp.windows.first { $0.isVisible && $0 != opened })
        front.window = settings
        try await shows(off)
        _ = try NSApp.mainMenu?.performKeyEquivalent(with: keyDown(51, .maskCommand))
        front.window = opened
        try await shows(["Mark as Unread", "Archive", "Move to Trash"])

        // Nor with the window hidden or minimised, and no other in front.
        front.window = nil
        try await shows(off)
        front.window = opened
        try await shows(["Mark as Unread", "Archive", "Move to Trash"])
        opened.miniaturize(nil)
        try await shows(off)
        _ = try NSApp.mainMenu?.performKeyEquivalent(with: keyDown(51, .maskCommand))
        opened.deminiaturize(nil)
        front.window = opened

        // Move to Trash, Command-Delete. Held down, it leaves the next conversation alone.
        try await shows(["Mark as Unread", "Archive", "Move to Trash"])
        #expect(list.numberOfRows == 2)
        try await window.press(51, .maskCommand, repeats: 4)
        try await eventually { list.numberOfRows == 1 && list.selectedRowIndexes == [0] }

        try await eventually { FakeGmailServer.editedLabels.count == 5 }
        #expect(FakeGmailServer.editedLabels["m-garden-1"] == ["TRASH"])
        #expect(FakeGmailServer.editedLabels["m-alias-1"] == ["UNREAD"])
        // Leaves the app as it opened.
        #expect(TestWindow(opened: settings).press("sign-out-button"))
        try await eventually { window.lists.isEmpty && opened.title == "Pillar" }
        settings.close()
        try await eventually { NSApp.windows.filter(\.isVisible) == [opened] }
    }
}

/// Has AppKit say that the app is active, with `window` in front, until `end()`. The tests' app never is, since macOS gives
/// the focus to whoever uses the Mac, and the menus act only on the window in front.
@MainActor
private final class InFront {
    var window: NSWindow? {
        didSet {
            oldValue?.resignKey()
            window?.becomeKey()
        }
    }
    private var replaced: [(method: Method, was: IMP)] = []

    init(_ window: NSWindow) {
        self.window = window
        let inFront: @convention(block) (AnyObject) -> NSWindow? = { [unowned self] _ in self.window }
        let isActive: @convention(block) (AnyObject) -> Bool = { _ in true }
        replace("keyWindow", with: inFront)
        replace("isActive", with: isActive)
        let isInFront: @convention(block) (NSWindow) -> Bool = { [unowned self] in $0 === self.window }
        replace("isKeyWindow", of: NSWindow.self, with: isInFront)
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        window.becomeKey()
    }

    func end() {
        for (method, was) in replaced { method_setImplementation(method, was) }
        window?.resignKey()
        NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
    }

    private func replace(_ name: String, of type: AnyClass = NSApplication.self, with block: Any) {
        guard let method = class_getInstanceMethod(type, NSSelectorFromString(name)) else { return }
        replaced.append((method, method_setImplementation(method, imp_implementationWithBlock(block))))
    }
}
