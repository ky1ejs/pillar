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
    func testAReportFromSettingsReachesTheService() {
        let app = SharedApp.start(auth: "signed-in")
        let settings = app.buttons["settings-button"]
        XCTAssertTrue(settings.appears(within: 15))
        let stub = element(app, "stub-report-service")
        XCTAssertTrue(stub.appears(within: 10))
        XCTAssertEqual(stub.label, "reports=0")
        settings.tap()

        let report = app.buttons["report-bug-button"]
        XCTAssertTrue(report.appears(within: 10), "Settings has no report button")
        report.tap()

        // Bugger's report screen: a text box for the description, and Submit, which waits for text.
        let text = app.textViews.firstMatch
        XCTAssertTrue(text.appears(within: 10), "The report screen didn't open")
        screenshot(app, "report-screen")
        text.tap()
        text.typeText("The inbox flickers when I pull down")
        // The keyboard covers Submit until it goes. Tapping the screen's own title area would also do.
        let submit = app.buttons["Submit"]
        XCTAssertTrue(submit.appears(within: 10))
        if !submit.isHittable { app.swipeDown(velocity: .slow) }
        submit.tap()

        XCTAssertTrue(
            stub.holds(NSPredicate(format: "label == %@", "reports=1 POST /v1/reports client=bugger"), within: 15),
            "The stub service got: \(stub.label)"
        )
        XCTAssertTrue(text.waitForNonExistence(timeout: 10), "The report screen stayed open")
    }
}
