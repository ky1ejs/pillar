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

    @MainActor
    func testAReportFromSettingsReachesTheService() throws {
        let app = SharedApp.start(auth: "signed-in")
        let settings = app.buttons["settings-button"]
        XCTAssertTrue(settings.appears(within: 15))
        let stub = element(app, "stub-report-service")
        XCTAssertTrue(stub.appears(within: 10))
        XCTAssertEqual(stub.label, "reports=0")
        settings.tap()

        let report = app.buttons["report-bug-button"]
        XCTAssertTrue(report.appears(within: 10), "Settings has no report button")
        let screen = app.frame
        let sheet = app.collectionViews.containing(.button, identifier: "report-bug-button").firstMatch.frame
        report.tap()

        // Bugger's report screen: a text box for the description, and Submit, which waits for text.
        let text = app.textViews.firstMatch
        XCTAssertTrue(text.appears(within: 10), "The report screen didn't open")
        screenshot(app, "report-screen")
        // Photos and dictation are on (decision 0097).
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label CONTAINS 'Add'")).firstMatch.exists,
                      "The report screen has no tile to add photos")
        XCTAssertTrue(app.buttons["Start speech recording"].exists, "The report screen has no microphone button")

        // The screenshot Bugger attached, full size in its annotation screen: Settings, which was over the inbox, with
        // no black bar painted over it, and black above it, where the inbox still shows (decision 0194).
        // One snapshot of the screen, not a query per image: each `.frame` read of an element is a round trip to the app.
        let snapshot = try app.snapshot()
        let thumbnail = try XCTUnwrap(snapshot.thumbnailFrame(width: 120, height: 180),
                                      "The report has no attached screenshot")
        app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: thumbnail.midX, dy: thumbnail.midY)).tap()
        XCTAssertTrue(app.navigationBars["Annotate"].appears(within: 10), "The attached screenshot didn't open")
        screenshot(app, "report-attached-screenshot")
        let image = try XCTUnwrap(app.images.allElementsBoundByIndex.first { $0.frame.width > 200 })
        let shot = try XCTUnwrap(image.screenshot().image.cgImage)
        let run = try XCTUnwrap(BlackBars.longestRun(in: shot, inside: sheet, on: screen))
        XCTAssertLessThan(run, 0.3, "The attached screenshot has a black bar \(run) of Settings wide")
        let above = CGRect(x: screen.minX, y: screen.minY, width: screen.width, height: sheet.minY - screen.minY)
        XCTAssertGreaterThan(try blackCoverage(in: shot, of: above, on: screen), 0.98, "What shows above Settings isn't black")
        app.navigationBars["Annotate"].buttons["Cancel"].tap()
        XCTAssertTrue(text.appears(within: 10))

        text.tap()
        text.typeText("Flickers on pull")
        // The keyboard covers Submit until it goes. Slow, so the report sheet doesn't take the swipe as an attempt
        // to close (it would then ask "Discard this report?" over Submit).
        let submit = app.buttons["Submit"]
        XCTAssertTrue(submit.appears(within: 10))
        if !submit.isHittable { app.swipeDown(velocity: .slow) }
        submit.tap()

        XCTAssertTrue(
            stub.holds(NSPredicate(format: "label == %@", "reports=1 POST /v1/reports client=bugger"), within: 15),
            "The stub service got: \(stub.label)"
        )
        XCTAssertTrue(text.disappears(within: 10), "The report screen stayed open")
    }
}

extension ReportTests {
    /// The goal's check 5 (PILLAR-211, decision 0047): a bug report's screenshot over the compose sheet shows the mail
    /// written in it black, and its buttons as they are. Two reports, one per state of the mockup, as the suggestions
    /// show in place of the rows under To: over "Find a recipient", with a mail written and "may" in To, the sender,
    /// To's chip and each suggestion row are black; over a written mail with two attachments, the sender, the To
    /// summary, the message that an address is already in To, the subject, the message and both previews are. Cancel, Send, the Cc/Bcc control, Photos, Files and
    /// a preview's remove button are never black.
    @MainActor
    func testFocusComposeIsBlackInABugReport() throws {
        defer { SharedApp.endLaunch() }
        var app = composeOnRecipients()
        type(app, "Weekend plans", into: "compose-subject")
        type(app, "Hi Maya, does Saturday still work?", into: "compose-body")
        let to = app.textViews["compose-to"].exists ? app.textViews["compose-to"] : app.textFields["compose-to"]
        XCTAssertTrue(to.appears(within: 5), "No To field")
        to.tap()
        to.typeText("ada@example.com, may")
        XCTAssertTrue(element(app, "compose-suggestion-2").appears(within: 10), "The suggestions didn't show")
        try checkReport(
            app, black: ["compose-from", "compose-to-chip-0", "compose-suggestion-0", "compose-suggestion-1",
                         "compose-suggestion-2"],
            shown: ["compose-cancel", "compose-send", "compose-copy-fields"], named: "find-a-recipient")

        SharedApp.endLaunch()
        app = composeOnRecipients()
        // Twice, so PILLAR-209's message for an address the mail already has shows under To, and stays: it goes
        // with the next change to a recipient field, so nothing is typed after the second comma.
        type(app, "maya@example.com, maya@example.com,", into: "compose-to")
        XCTAssertEqual(element(app, "compose-notice-to").label, "maya@example.com is already in To")
        type(app, "Weekend plans", into: "compose-subject")
        type(app, "Hi Maya, does Saturday still work?", into: "compose-body")
        let hook = app.buttons["compose-attach-test-file"]
        XCTAssertTrue(hook.appears(within: 5), "No Debug attach hook")
        hook.tap()
        hook.tap()
        XCTAssertTrue(element(app, "compose-attachment-1").appears(within: 5), "The second attachment has no preview")
        XCTAssertTrue(app.keyboards.firstMatch.disappears(within: 5), "The keyboard stayed")
        try checkReport(
            app, black: ["compose-from", "compose-to-summary", "compose-notice-to", "compose-subject",
                         "compose-body", "compose-attachment-0", "compose-attachment-1"],
            shown: ["compose-cancel", "compose-send", "compose-copy-fields", "compose-photos", "compose-files",
                    "compose-remove-attachment-0"],
            named: "write")
    }

    /// A fresh launch on the fake Gmail's `recipients` mail, with a new mail open and its sender listed.
    @MainActor
    private func composeOnRecipients() -> XCUIApplication {
        let app = SharedApp.launch(auth: "signed-in", gmail: "recipients")
        XCTAssertTrue(element(app, "inbox-row-t-lunch").appears(within: 15), "The recipients mail didn't sync")
        XCTAssertTrue(element(app, "splash-view").disappears(within: 10), "The splash stayed")
        app.buttons["compose-button"].tap()
        XCTAssertTrue(element(app, "compose-view").appears(within: 10), "The compose sheet didn't open")
        XCTAssertTrue(app.buttons.matching(identifier: "compose-from").firstMatch
            .holds(NSPredicate(format: "value CONTAINS %@", "sam@example.com"), within: 10), "No sender")
        return app
    }

    @MainActor
    private func type(_ app: XCUIApplication, _ text: String, into id: String) {
        let field = app.textFields[id].exists ? app.textFields[id] : app.textViews[id]
        XCTAssertTrue(field.appears(within: 5), "No field \(id)")
        field.tap()
        field.typeText(text)
    }

    /// Opens a bug report over the app as it is, and checks its screenshot: each element in `black` is black, each in
    /// `shown` is not, and each of them is on screen and not black in the app itself.
    @MainActor
    private func checkReport(_ app: XCUIApplication, black: [String], shown: [String], named name: String) throws {
        // Once the rows have stopped moving: a preview just added slides in.
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        let screen = app.frame
        // The sheet's width within its margins, the screen's height: the sending address and Send sit above the
        // sheet's scrolling area.
        let area = element(app, "compose-view").frame
        let sheet = CGRect(x: area.minX + 16, y: screen.minY, width: area.width - 32, height: screen.height)
        let regions = (black + shown).map { id in
            let element = app.descendants(matching: .any).matching(identifier: id).firstMatch
            XCTAssertTrue(element.exists, "No \(id) on screen")
            // Within the sheet's margins, as much of it as is: an image's preview reads as wide as its filled
            // thumbnail, which the preview clips (PILLAR-212 has it). The sheet's, not the screen's: on CI's iPhone
            // Duo the sheet is narrower than the screen.
            let frame = element.frame.intersection(sheet)
            XCTAssertFalse(frame.isEmpty, "\(id) isn't on screen: \(element.frame)")
            return (id, frame)
        }
        let source = app.screenshot()
        let sourceImage = try XCTUnwrap(source.image.cgImage)
        let attachment = XCTAttachment(screenshot: source)
        attachment.name = "compose-report-source-\(name)"
        attachment.lifetime = .keepAlways
        add(attachment)

        SharedApp.report()
        XCTAssertTrue(app.textViews.firstMatch.appears(within: 10), "Bugger didn't open")
        let thumbnail = try XCTUnwrap(app.snapshot().thumbnailFrame(width: 120, height: 180),
                                      "The report has no attached screenshot")
        app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: thumbnail.midX, dy: thumbnail.midY)).tap()
        XCTAssertTrue(app.navigationBars["Annotate"].appears(within: 10), "The attached screenshot didn't open")
        let image = try XCTUnwrap(app.images.allElementsBoundByIndex.first { $0.frame.width > 200 })
        let shot = image.screenshot()
        let report = XCTAttachment(screenshot: shot)
        report.name = "compose-report-\(name)"
        report.lifetime = .keepAlways
        add(report)
        let reportImage = try XCTUnwrap(shot.image.cgImage)
        for (id, frame) in regions {
            XCTAssertLessThan(try blackCoverage(in: sourceImage, of: frame, on: screen), 0.5,
                              "\(id) is black in the app itself, so the report can't show it was painted")
            let coverage = try blackCoverage(in: reportImage, of: frame, on: screen)
            if black.contains(id) {
                XCTAssertGreaterThan(coverage, 0.98, "\(id) isn't black in the \(name) report (\(coverage))")
            } else {
                XCTAssertLessThan(coverage, 0.5, "\(id) is black in the \(name) report (\(coverage))")
            }
        }
    }

    /// The share of black in `region` of the screen, read from `image` of the whole screen, which the report's
    /// annotation view scales to fit.
    private func blackCoverage(in image: CGImage, of region: CGRect, on screen: CGRect) throws -> Double {
        XCTAssertFalse(region.isEmpty)
        XCTAssertTrue(screen.contains(region), "\(region) isn't on screen")
        let x = CGFloat(image.width) / screen.width, y = CGFloat(image.height) / screen.height
        let rect = CGRect(x: (region.minX - screen.minX) * x, y: (region.minY - screen.minY) * y,
                          width: region.width * x, height: region.height * y).insetBy(dx: 4, dy: 4)
        let crop = try XCTUnwrap(image.cropping(to: rect))
        return try XCTUnwrap(BlackBars.coverage(in: crop))
    }
}

/// The solid black Bugger paints over a marked view. Text is never this wide.
enum BlackBars {
    /// The longest run of black pixels along one row of `image`, as a share of its width.
    static func longestRun(in image: UIImage) -> Double? {
        guard let cgImage = image.cgImage else { return nil }
        return measure(cgImage)?.longestRun
    }

    /// The same for a sheet at `sheet` of `screen`, from `image` of the whole screen: without the sheet's rim and
    /// corners, which are black with what shows around it (decision 0194).
    static func longestRun(in image: CGImage, inside sheet: CGRect, on screen: CGRect) -> Double? {
        let scale = CGFloat(image.width) / screen.width
        let inside = sheet.intersection(screen).insetBy(dx: 24, dy: 24).offsetBy(dx: -screen.minX, dy: -screen.minY)
        return image.cropping(to: inside.applying(CGAffineTransform(scaleX: scale, y: scale)))
            .flatMap(measure)?.longestRun
    }

    /// The share of pixels Bugger covered in a crop of its report attachment.
    static func coverage(in image: CGImage) -> Double? {
        measure(image)?.coverage
    }

    private static func measure(_ cgImage: CGImage) -> (longestRun: Double, coverage: Double)? {
        let width = cgImage.width, height = cgImage.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        // Draw inside `withUnsafeMutableBytes`: the pointer is valid for the whole draw, not just the `CGContext` call.
        let drawn = pixels.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        var longest = 0, black = 0
        for y in 0..<height {
            var run = 0
            for x in 0..<width {
                let i = (y * width + x) * 4
                if pixels[i] < 8, pixels[i + 1] < 8, pixels[i + 2] < 8 {
                    run += 1
                    black += 1
                    longest = max(longest, run)
                } else {
                    run = 0
                }
            }
        }
        return (Double(longest) / Double(width), Double(black) / Double(width * height))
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
