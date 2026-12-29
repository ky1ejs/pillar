import Testing
import UIKit
@testable import Pillar

/// What stays in the app's own asset catalogue: the launch screen's colour and image, and the accent colour. The brand's
/// other colours and images are `PillarUI`'s, and its tests look them up.
@MainActor
struct LaunchScreenTests {
    @Test(arguments: ["Background", "AccentColor"])
    func theAppsOwnColoursAreInTheCatalogue(name: String) throws {
        let colour = try #require(UIColor(named: name))
        let light = colour.resolvedColor(with: UITraitCollection(userInterfaceStyle: .light))
        let dark = colour.resolvedColor(with: UITraitCollection(userInterfaceStyle: .dark))
        #expect(light != dark)
    }

    @Test func theLaunchImageIsInTheCatalogue() {
        #expect(UIImage(named: "LaunchMark") != nil)
    }

    @Test func theLaunchScreenUsesTheCatalogue() throws {
        let launch = try #require(Bundle.main.object(forInfoDictionaryKey: "UILaunchScreen") as? [String: Any])
        #expect(launch["UIColorName"] as? String == "Background")
        #expect(launch["UIImageName"] as? String == "LaunchMark")
    }
}
