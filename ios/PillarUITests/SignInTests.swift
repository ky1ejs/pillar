import XCTest

/// Sign-in on the fake Google client and fake mail service (AppEnvironment's launch arguments). Nothing here
/// reaches Google or the service. Identifiers are kept in step with the ones the unit tests pin.
final class SignInTests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    private func launch(auth: String, service: String = "ok") -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--pillar-fake-auth=\(auth)", "--pillar-fake-service=\(service)"]
        app.launch()
        return app
    }

    @MainActor
    private func element(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any)[id]
    }

    @MainActor
    func testSignInReachesTheSignedInRootView() {
        let app = launch(auth: "signed-out")
        let button = app.buttons["sign-in-button"]
        XCTAssertTrue(button.waitForExistence(timeout: 10))
        button.tap()

        XCTAssertTrue(element(app, "root-view").waitForExistence(timeout: 10), "Signing in didn't reach the root view")

        app.buttons["settings-button"].tap()
        let handOff = element(app, "service-hand-off")
        XCTAssertTrue(handOff.waitForExistence(timeout: 10))
        XCTAssertEqual(handOff.label, "The mail service has the sign-in.")

        app.buttons["sign-out-button"].tap()
        XCTAssertTrue(element(app, "sign-in-view").waitForExistence(timeout: 10), "Signing out didn't show sign-in")
    }

    @MainActor
    func testUnreachableServiceStillSignsIn() {
        let app = launch(auth: "signed-out", service: "unreachable")
        let button = app.buttons["sign-in-button"]
        XCTAssertTrue(button.waitForExistence(timeout: 10))
        button.tap()

        XCTAssertTrue(element(app, "root-view").waitForExistence(timeout: 10))
        app.buttons["settings-button"].tap()
        let handOff = element(app, "service-hand-off")
        XCTAssertTrue(handOff.waitForExistence(timeout: 10))
        XCTAssertTrue(handOff.label.contains("keeps trying"), "Got: \(handOff.label)")
    }

    @MainActor
    func testRefusedHandOffCanBeLinkedAgain() {
        let app = launch(auth: "signed-out", service: "refuses")
        let button = app.buttons["sign-in-button"]
        XCTAssertTrue(button.waitForExistence(timeout: 10))
        button.tap()

        XCTAssertTrue(element(app, "root-view").waitForExistence(timeout: 10))
        app.buttons["settings-button"].tap()
        let handOff = element(app, "service-hand-off")
        XCTAssertTrue(handOff.waitForExistence(timeout: 10))
        XCTAssertTrue(handOff.label.contains("isn't linked"), "Got: \(handOff.label)")

        app.buttons["link-service-button"].tap()
        let linked = NSPredicate(format: "label == %@", "The mail service has the sign-in.")
        expectation(for: linked, evaluatedWith: handOff)
        waitForExpectations(timeout: 10)
    }

    @MainActor
    func testNotLinkedSurvivesARelaunchAndCanBeLinked() {
        // A session restored after its owed code expired: Settings still says not linked and offers Link.
        let app = launch(auth: "signed-in-expired")
        XCTAssertTrue(element(app, "root-view").waitForExistence(timeout: 10))
        app.buttons["settings-button"].tap()
        let handOff = element(app, "service-hand-off")
        XCTAssertTrue(handOff.waitForExistence(timeout: 10))
        XCTAssertTrue(handOff.label.contains("isn't linked"), "Got: \(handOff.label)")
        XCTAssertTrue(handOff.label.contains("expired"), "Got: \(handOff.label)")

        app.buttons["link-service-button"].tap()
        let linked = NSPredicate(format: "label == %@", "The mail service has the sign-in.")
        expectation(for: linked, evaluatedWith: handOff)
        waitForExpectations(timeout: 10)
    }

    @MainActor
    func testLinkWithAnotherAccountIsRefused() {
        let app = launch(auth: "link-other-account")
        XCTAssertTrue(element(app, "root-view").waitForExistence(timeout: 10))
        app.buttons["settings-button"].tap()
        XCTAssertTrue(app.buttons["link-service-button"].waitForExistence(timeout: 10))
        app.buttons["link-service-button"].tap()

        let handOff = element(app, "service-hand-off")
        let refused = NSPredicate(format: "label CONTAINS %@", "different Google account (sam@example.com)")
        expectation(for: refused, evaluatedWith: handOff)
        waitForExpectations(timeout: 10)
        XCTAssertTrue(app.buttons["link-service-button"].exists, "Link should still be offered")
    }

    @MainActor
    func testOfflineLaunchWithAKeptSessionOpensOnTheRootView() {
        let app = launch(auth: "offline")
        XCTAssertTrue(element(app, "root-view").waitForExistence(timeout: 10))
    }

    @MainActor
    func testRestoredSessionOpensOnTheRootView() {
        let app = launch(auth: "signed-in")
        XCTAssertTrue(element(app, "root-view").waitForExistence(timeout: 10))
        // The hand-off state comes from the kept session record.
        app.buttons["settings-button"].tap()
        let handOff = element(app, "service-hand-off")
        XCTAssertTrue(handOff.waitForExistence(timeout: 10))
        XCTAssertEqual(handOff.label, "The mail service has the sign-in.")
    }

    @MainActor
    func testFailedSignInShowsTheError() {
        let app = launch(auth: "sign-in-fails")
        let button = app.buttons["sign-in-button"]
        XCTAssertTrue(button.waitForExistence(timeout: 10))
        button.tap()

        XCTAssertTrue(element(app, "sign-in-error").waitForExistence(timeout: 10), "No error after a failed sign-in")
        XCTAssertTrue(button.isEnabled, "The button should allow another try")
    }

    @MainActor
    func testNotConfiguredSaysSo() {
        let app = launch(auth: "not-configured")
        XCTAssertTrue(element(app, "sign-in-not-configured").waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["sign-in-button"].isEnabled)
    }
}
