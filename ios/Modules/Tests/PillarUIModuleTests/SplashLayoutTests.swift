import CoreGraphics
import Foundation
import Testing
@testable import PillarUI

/// The splash takes over from the launch screen in place, so the launch image is the splash's mark and wordmark,
/// stacked at the splash's sizes. The launch image stays in the app's catalogue (the launch screen reads it there), so
/// the check reads the two SVG files from the source tree.
struct SplashLayoutTests {
    private static let ios = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    /// The UI tests find the splash by this identifier, written out in them, so changing it breaks them.
    @Test func theSplashHasTheIdentifierTheUITestsLookFor() {
        #expect(SplashView.accessibilityIdentifier == "splash-view")
    }

    /// The width and height an SVG file's root element declares.
    private func size(of path: String) throws -> CGSize {
        let svg = try String(contentsOf: Self.ios.appending(path: path), encoding: .utf8)
        let root = String(svg.prefix { $0 != ">" })
        func attribute(_ name: String) throws -> CGFloat {
            let key = " \(name)=\""
            let start = try #require(root.range(of: key), "\(path) has no \(name)")
            let value = root[start.upperBound...].prefix { $0 != "\"" }
            return CGFloat(try #require(Double(value), "\(path)'s \(name) isn't a number"))
        }
        return CGSize(width: try attribute("width"), height: try attribute("height"))
    }

    @Test func theLaunchImageIsTheSplashsLayout() throws {
        let launch = try size(of: "Pillar/Assets.xcassets/LaunchMark.imageset/LaunchMark.svg")
        let wordmark = try size(of: "Modules/Sources/PillarUI/Resources/Assets.xcassets/Wordmark.imageset/Wordmark.svg")
        #expect(abs(launch.height - (SplashView.markHeight + SplashView.gap + wordmark.height)) < 0.5)
        #expect(abs(launch.width - max(SplashView.markHeight * PillarMarkDrawing.aspect, wordmark.width)) < 0.5)
    }

    /// The launch screen reads the app's own `Background`, and views read the module's: one colour, kept in two places.
    @Test func theLaunchScreensBackgroundIsThemesBackground() throws {
        let app = try Data(contentsOf: Self.ios.appending(path: "Pillar/Assets.xcassets/Background.colorset/Contents.json"))
        let module = try Data(
            contentsOf: Self.ios.appending(
                path: "Modules/Sources/PillarUI/Resources/Assets.xcassets/Background.colorset/Contents.json"))
        #expect(app == module)
    }
}
