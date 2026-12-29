import Foundation
import SwiftUI
import Testing
@testable import PillarUI

/// A colour or image missing from the module's catalogue shows as nothing and fails no build, so each one the module
/// names is looked up here, the way the views look it up.
private let tokens: [(name: String, colour: Color)] = [
    ("background", Theme.background), ("surface", Theme.surface), ("textPrimary", Theme.textPrimary),
    ("textSecondary", Theme.textSecondary), ("tintFill", Theme.tintFill), ("onTint", Theme.onTint),
    ("error", Theme.error),
]

@MainActor
struct BrandAssetsTests {
    private func resolved(_ colour: Color, _ scheme: ColorScheme) -> Color.Resolved {
        var environment = EnvironmentValues()
        environment.colorScheme = scheme
        return colour.resolve(in: environment)
    }

    @Test(arguments: tokens.map(\.name))
    func everyThemeColourIsInTheCatalogue(name: String) throws {
        let colour = try #require(tokens.first { $0.name == name }).colour
        for scheme in [ColorScheme.light, .dark] {
            #expect(resolved(colour, scheme).opacity == 1, "\(name) is missing in \(scheme)")
        }
    }

    @Test(arguments: ["background", "surface", "textPrimary", "textSecondary", "error"])
    func adaptiveColoursChangeInDarkMode(name: String) throws {
        let colour = try #require(tokens.first { $0.name == name }).colour
        let (light, dark) = (resolved(colour, .light), resolved(colour, .dark))
        #expect((light.red, light.green, light.blue) != (dark.red, dark.green, dark.blue))
    }

    /// The wordmark is a template image: drawn in black, it leaves some pixels opaque. An image that isn't in the
    /// catalogue draws nothing, so the renderer has no pixels to hand back.
    @Test func theWordmarkIsInTheCatalogue() throws {
        let renderer = ImageRenderer(content: PillarWordmark(height: 40).foregroundStyle(.black))
        renderer.scale = 1
        let image = try #require(renderer.cgImage, "The wordmark draws nothing")
        #expect(image.height == 40)
        let data = try #require(image.dataProvider?.data as Data?)
        #expect(data.contains { $0 != 0 }, "The wordmark's pixels are all clear")
    }

    @Test func theWordmarkTakesItsColourFromTheView() throws {
        func pixels(_ colour: Color) throws -> [UInt8] {
            let renderer = ImageRenderer(content: PillarWordmark(height: 40).foregroundStyle(colour))
            renderer.scale = 1
            return Array(try #require(renderer.cgImage?.dataProvider?.data as Data?))
        }
        #expect(try pixels(.black) != pixels(.white))
    }
}
