import AppKit
import Foundation
import Testing
@testable import PillarMac

@MainActor
struct MainWindowTests {
    @Test func theAppOpensOneWindow() async throws {
        // The host app may still be opening it when the first test starts.
        for _ in 0..<100 where NSApp.windows.filter(\.isVisible).isEmpty {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(NSApp.windows.filter(\.isVisible).map(\.title) == ["Pillar"])
    }

    /// The window's view, drawn to a PNG in each appearance. An empty view, or one whose mark or background is missing
    /// from the asset catalogue, fails: the pillar box's red has to be in the middle and the background at the corner.
    @Test(arguments: [
        (NSAppearance.Name.aqua, "main-window-light", 0xF6F1E7),
        (NSAppearance.Name.darkAqua, "main-window-dark", 0x121317),
    ])
    func theMainWindowShowsTheBrandMark(appearance: NSAppearance.Name, name: String, background: Int) throws {
        let image = try capture(
            MainWindowView(), named: name, size: CGSize(width: 1100, height: 720), appearance: appearance
        )
        let corner = try colour(of: image, x: 4, y: 4)
        #expect(distance(corner, background) < 0.05, "the corner is \(corner)")
        // A little above the middle: the pillar box's body, clear of its slot, its plate and the name below it.
        let middle = try colour(of: image, x: image.pixelsWide / 2, y: image.pixelsHigh * 47 / 100)
        #expect(distance(middle, 0xC41E2A) < 0.1, "the middle is \(middle)")
    }

    private func colour(of image: NSBitmapImageRep, x: Int, y: Int) throws -> [Double] {
        let colour = try #require(image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
        return [colour.redComponent, colour.greenComponent, colour.blueComponent].map(Double.init)
    }

    /// How far apart two colours are in the component that differs most, from 0 to 1. `hex` is 0xRRGGBB.
    private func distance(_ colour: [Double], _ hex: Int) -> Double {
        zip(colour, [16, 8, 0]).map { abs($0 - Double((hex >> $1) & 0xFF) / 255) }.max() ?? 1
    }
}
