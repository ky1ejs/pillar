import AccountFeature
import AppKit
import Foundation
import SwiftUI
import Testing
@testable import PillarMac

@MainActor
struct MainWindowTests {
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
