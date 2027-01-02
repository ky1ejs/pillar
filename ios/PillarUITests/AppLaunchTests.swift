import XCTest

/// XCTest runs the test classes in the order of their names, so this one's name puts it first: its launch is the one
/// the other UI tests share (`SharedApp`), and none of them has to launch the app first. Named `LaunchTests` it ran
/// after `InboxTests`, which then paid for a launch of its own.
final class AppLaunchTests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testLaunchShowsSignIn() {
        // A launch on the fake Google client and service with no session kept. Tests never take the real sign-in
        // path, which would reach Google and the service once a local config holds real client IDs.
        // A real launch, which the other UI tests then share (`SharedApp`).
        let app = SharedApp.launch(auth: "signed-out")

        // Kept in step with SignInView.ID, which AccountFeature's tests pin.
        let signIn = app.descendants(matching: .any)["sign-in-view"]
        XCTAssertTrue(signIn.appears(within: 10), "The sign-in screen didn't appear after launch")
    }
}
