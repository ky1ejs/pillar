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
        // One snapshot of the screen, not a query per image: each `.frame` read of an element is a round trip to the app.
        let snapshot = try app.snapshot()
        let thumbnail = try XCTUnwrap(snapshot.thumbnailFrame(width: 120, height: 180),
                                      "The report has no attached screenshot")
        lap("find-thumbnail")
        app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: thumbnail.midX, dy: thumbnail.midY)).tap()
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
        text.typeText("Flickers on pull")
        lap("typing")
        // The keyboard covers Submit until it goes. Tapping the screen's own title area would also do.
        let submit = app.buttons["Submit"]
        XCTAssertTrue(submit.appears(within: 10))
        if !submit.isHittable { app.swipeDown() }
        submit.tap()
        lap("keyboard-dismiss")

        XCTAssertTrue(
            stub.holds(NSPredicate(format: "label == %@", "reports=1 POST /v1/reports client=bugger"), within: 15),
            "The stub service got: \(stub.label)"
        )
        lap("submit-reaches-stub")
        XCTAssertTrue(text.disappears(within: 10), "The report screen stayed open")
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
        let drawn = pixels.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        // The test target is built unoptimised, where indexing an array is a call per pixel; a raw pointer is not.
        let longest = pixels.withUnsafeBufferPointer { p -> Int in
            var longest = 0
            for y in 0..<height {
                var run = 0
                var i = y * width * 4
                for _ in 0..<width {
                    if p[i] < 8, p[i + 1] < 8, p[i + 2] < 8 {
                        run += 1
                        if run > longest { longest = run }
                    } else {
                        run = 0
                    }
                    i += 4
                }
            }
            return longest
        }
        return Double(longest) / Double(width)
    }
}

extension XCUIElementSnapshot {
    /// The frame of the first image in the tree that is `width` by `height` points, give or take two.
    func thumbnailFrame(width: CGFloat, height: CGFloat) -> CGRect? {
        if elementType == .image, abs(frame.width - width) < 2, abs(frame.height - height) < 2 { return frame }
        for child in children {
            if let found = child.thumbnailFrame(width: width, height: height) { return found }
        }
        return nil
    }
}
