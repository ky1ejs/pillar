import XCTest

/// A bug report from Settings, on the fake sign-in. The app's stub service (`StubReportService`) takes the report,
/// so nothing leaves the simulator; it shows what it received as the element `stub-report-service`.
final class ReportTests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    private func element(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any)[id]
    }

    @MainActor
    private func screenshot(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private var mark = Date()
    private var laps: [String] = []
    private func lap(_ name: String) {
        let now = Date()
        laps.append(String(format: "PILLAR96-TIMING %@ %.2f", name, now.timeIntervalSince(mark)))
        mark = now
    }

    @MainActor
    func testAReportFromSettingsReachesTheService() throws {
        mark = Date()
        defer {
            let a = XCTAttachment(string: laps.joined(separator: "\n"))
            a.name = "report-timings.txt"
            a.lifetime = .keepAlways
            add(a)
        }
        let app = SharedApp.start(auth: "signed-in")
        lap("start")
        let settings = app.buttons["settings-button"]
        XCTAssertTrue(settings.appears(within: 15))
        let stub = element(app, "stub-report-service")
        XCTAssertTrue(stub.appears(within: 10))
        XCTAssertEqual(stub.label, "reports=0")
        settings.tap()
        lap("settings-appeared+stub")

        let report = app.buttons["report-bug-button"]
        XCTAssertTrue(report.appears(within: 10), "Settings has no report button")
        report.tap()
        lap("settings-open")

        // Bugger's report screen: a text box for the description, and Submit, which waits for text.
        let text = app.textViews.firstMatch
        XCTAssertTrue(text.appears(within: 10), "The report screen didn't open")
        screenshot(app, "report-screen")
        lap("report-screen-open")

        // The screenshot Bugger attached, full size in its annotation screen: Settings, which covered the inbox,
        // with no black bar painted over it (mail is marked black only while it is the screen in view).
        let thumbnail = app.images.allElementsBoundByIndex.first {
            abs($0.frame.width - 120) < 2 && abs($0.frame.height - 180) < 2
        }
        let attached = try XCTUnwrap(thumbnail, "The report has no attached screenshot")
        attached.tap()
        XCTAssertTrue(app.navigationBars["Annotate"].appears(within: 10), "The attached screenshot didn't open")
        lap("annotate-open")
        let shot = app.screenshot()
        screenshot(app, "report-attached-screenshot")
        lap("screenshot+attach")
        let run = try XCTUnwrap(BlackBars.longestRun(in: shot.image))
        lap("blackbars")
        XCTAssertLessThan(run, 0.3, "The attached screenshot has a black bar \(run) of the screen wide")
        app.navigationBars["Annotate"].buttons["Cancel"].tap()
        XCTAssertTrue(text.appears(within: 10))
        lap("cancel-annotate")

        text.tap()
        text.typeText("The inbox flickers when I pull down")
        lap("typing")
        // The keyboard covers Submit until it goes. Tapping the screen's own title area would also do.
        let submit = app.buttons["Submit"]
        XCTAssertTrue(submit.appears(within: 10))
        if !submit.isHittable { app.swipeDown(velocity: .slow) }
        submit.tap()
        lap("keyboard-dismiss")

        XCTAssertTrue(
            stub.holds(NSPredicate(format: "label == %@", "reports=1 POST /v1/reports client=bugger"), within: 15),
            "The stub service got: \(stub.label)"
        )
        lap("submit-reaches-stub")
        XCTAssertTrue(text.waitForNonExistence(timeout: 10), "The report screen stayed open")
        lap("screen-closes")
    }
}

/// The solid black Bugger paints over a marked view. Text is never this wide.
enum BlackBars {
    /// The longest run of black pixels along one row of `image`, as a share of its width.
    static func longestRun(in image: UIImage) -> Double? {
        guard let cgImage = image.cgImage else { return nil }
        let width = cgImage.width, height = cgImage.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(
            data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        var longest = 0
        for y in 0..<height {
            var run = 0
            for x in 0..<width {
                let i = (y * width + x) * 4
                if pixels[i] < 8, pixels[i + 1] < 8, pixels[i + 2] < 8 {
                    run += 1
                    longest = max(longest, run)
                } else {
                    run = 0
                }
            }
        }
        return Double(longest) / Double(width)
    }
}
