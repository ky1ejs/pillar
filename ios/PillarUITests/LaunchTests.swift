import XCTest

final class LaunchTests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testLaunchShowsSignIn() {
        // A plain launch, on the real sign-in path. With the committed placeholder settings it says sign-in isn't
        // configured; either way a fresh simulator has no session, so it shows the sign-in screen.
        let app = XCUIApplication()
        app.launch()

        // Kept in step with SignInView.ID, which the unit tests pin.
        let signIn = app.descendants(matching: .any)["sign-in-view"]
        XCTAssertTrue(signIn.waitForExistence(timeout: 10), "The sign-in screen didn't appear after launch")
    }
}
