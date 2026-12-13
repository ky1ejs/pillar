import XCTest

final class LaunchTests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testLaunchShowsSignIn() {
        // A launch on the fake Google client and service with no session kept. Tests never take the real sign-in
        // path, which would reach Google and the service once a local config holds real client IDs.
        // A real launch, which the other UI tests then share (`SharedApp`).
        let app = SharedApp.launch(auth: "signed-out")

        // Kept in step with SignInView.ID, which the unit tests pin.
        let signIn = app.descendants(matching: .any)["sign-in-view"]
        XCTAssertTrue(signIn.appears(within: 10), "The sign-in screen didn't appear after launch")
    }
}
