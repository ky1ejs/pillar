import XCTest

final class LaunchTests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testLaunchShowsRootView() {
        let app = XCUIApplication()
        app.launch()

        // Kept in step with RootView.accessibilityIdentifier, which the unit tests pin.
        let root = app.descendants(matching: .any)["root-view"]
        XCTAssertTrue(root.waitForExistence(timeout: 10), "The root view didn't appear after launch")
    }
}
