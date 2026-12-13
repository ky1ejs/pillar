import CoreFoundation
import XCTest

/// One launch of the app, shared by every UI test. A launch takes most of a UI test's time on CI, so a test
/// switches the running app to its scenario (the app's `UITestScenarios`) rather than relaunching it. A switch
/// builds a fresh sign-in on the scenario's fakes and starts the views afresh, as a launch on them would.
///
/// Kept in step with `UITestScenarios` in the app, whose names the unit tests pin.
@MainActor
enum SharedApp {
    static let uiTestsArgument = "--pillar-ui-tests"
    static let scenarioPrefix = "dev.kylejs.pillar.ui-tests.scenario."
    static let labelID = "ui-test-scenario"

    private static var app: XCUIApplication?
    /// Switches since the launch, as the app counts them.
    private static var switches = 0

    /// Launches the app afresh on these fakes; later tests share the launch.
    @discardableResult
    static func launch(auth: String, service: String = "ok") -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = [uiTestsArgument, "--pillar-fake-auth=\(auth)", "--pillar-fake-service=\(service)"]
        app.launch()
        self.app = app
        switches = 0
        return app
    }

    /// The app on these fakes, with nothing left from an earlier test: the running app switched to them, or a
    /// fresh launch if none is running.
    static func start(auth: String, service: String = "ok") -> XCUIApplication {
        guard let app, app.state == .runningForeground else {
            return launch(auth: auth, service: service)
        }
        let scenario = "\(auth).\(service)"
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName((scenarioPrefix + scenario) as CFString),
            nil,
            nil,
            true
        )
        switches += 1
        let label = app.descendants(matching: .any)[labelID]
        guard label.holds(NSPredicate(format: "label == %@", "\(scenario) \(switches)")) else {
            // A switch that doesn't take is a failure, not a slower pass. Relaunch so the test's own checks still run.
            XCTFail("scenario \(scenario) didn't take; the label reads \(label.exists ? label.label : "nothing")")
            return launch(auth: auth, service: service)
        }
        return app
    }
}

extension XCUIElement {
    /// Whether the element exists within `timeout`, checked at once and then every tenth of a second. XCTest's
    /// own `waitForExistence(timeout:)` and predicate expectations first check after a second, and then once a
    /// second, so each wait for something already on screen cost a second.
    @MainActor
    func appears(within timeout: TimeInterval = 10) -> Bool {
        holds(NSPredicate(value: true), within: timeout)
    }

    /// Whether `predicate` holds for the element within `timeout`, checked at once and then every tenth of a
    /// second.
    @MainActor
    func holds(_ predicate: NSPredicate, within timeout: TimeInterval = 10) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if exists, predicate.evaluate(with: self) { return true }
            if Date() >= deadline { return false }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
    }
}
