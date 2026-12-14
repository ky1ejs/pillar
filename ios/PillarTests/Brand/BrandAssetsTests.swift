import Testing
import UIKit
@testable import Pillar

/// Every colour set in the catalogue, by name, including those no view uses yet (`TintPressed`, `Separator`,
/// `Flag`).
private let colorSetNames = [
    "Background", "Surface", "TextPrimary", "TextSecondary", "AccentColor", "TintFill", "TintPressed", "OnTint",
    "Error", "Separator", "Flag",
]

@MainActor
struct BrandAssetsTests {
    @Test(arguments: colorSetNames)
    func everyThemeColourIsInTheCatalogue(name: String) {
        #expect(UIColor(named: name) != nil)
    }

    @Test(arguments: ["Background", "Surface", "TextPrimary", "TextSecondary", "AccentColor", "Error"])
    func adaptiveColoursChangeInDarkMode(name: String) throws {
        let colour = try #require(UIColor(named: name))
        let light = colour.resolvedColor(with: UITraitCollection(userInterfaceStyle: .light))
        let dark = colour.resolvedColor(with: UITraitCollection(userInterfaceStyle: .dark))
        #expect(light != dark)
    }

    @Test(arguments: ["LaunchMark", "Wordmark"])
    func launchAndSplashImagesAreInTheCatalogue(name: String) {
        #expect(UIImage(named: name) != nil)
    }

    @Test func theLaunchScreenUsesTheCatalogue() throws {
        let launch = try #require(Bundle.main.object(forInfoDictionaryKey: "UILaunchScreen") as? [String: Any])
        #expect(launch["UIColorName"] as? String == "Background")
        #expect(launch["UIImageName"] as? String == "LaunchMark")
    }

    @Test func theLaunchImageIsTheSplashsLayout() throws {
        // The splash takes over from the launch screen in place: the launch image is the splash's mark and
        // wordmark, stacked at the splash's sizes.
        let launch = try #require(UIImage(named: "LaunchMark"))
        let wordmark = try #require(UIImage(named: "Wordmark"))
        let height = SplashView.markHeight + SplashView.gap + wordmark.size.height
        #expect(abs(launch.size.height - height) < 0.5)
        #expect(abs(launch.size.width - max(SplashView.markHeight * PillarMarkDrawing.aspect, wordmark.size.width)) < 0.5)
    }
}
