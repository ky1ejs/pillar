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
    static let releaseName = "dev.kylejs.pillar.ui-tests.release-gmail"
    static let reportName = "dev.kylejs.pillar.ui-tests.report"
    static let quitName = "dev.kylejs.pillar.ui-tests.quit"

    private static var app: XCUIApplication?
    /// Switches since the launch, as the app counts them.
    private static var switches = 0

    /// Launches the app afresh on these fakes; later tests share the launch. `gmail` is a fake Gmail mode
    /// (`FakeGmailServer`), nil for the app's own choice (`fixture`); `keepStore` keeps the store an earlier launch or
    /// scenario left; `arguments` go after the app's own, such as a text size for UIKit. A launch with arguments
    /// should be ended (`endLaunch()`) when its test is done, so the next test doesn't share it.
    @discardableResult
    static func launch(auth: String, service: String = "ok", gmail: String? = nil, keepStore: Bool = false,
                       arguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = [uiTestsArgument, "--pillar-fake-auth=\(auth)", "--pillar-fake-service=\(service)"]
            + (gmail.map { ["--pillar-fake-gmail=\($0)"] } ?? [])
            + (keepStore ? ["--pillar-keep-store"] : [])
            + arguments
        app.launch()
        self.app = app
        switches = 0
        return app
    }

    /// The app on these fakes, with nothing left from an earlier test but, with `keepStore`, the store: the running
    /// app switched to them, or a fresh launch if none is running.
    static func start(auth: String, service: String = "ok", gmail: String? = nil, keepStore: Bool = false)
        -> XCUIApplication {
        guard let app, app.state == .runningForeground else {
            return launch(auth: auth, service: service, gmail: gmail, keepStore: keepStore)
        }
        var scenario = "\(auth).\(service)"
        if gmail != nil || keepStore {
            scenario += ".\(gmail ?? "fixture")" + (keepStore ? ".keep-store" : "")
        }
        post(scenarioPrefix + scenario)
        switches += 1
        let label = app.descendants(matching: .any)[labelID]
        guard label.holds(NSPredicate(format: "label == %@", "\(scenario) \(switches)")) else {
            // A switch that doesn't take is a failure, not a slower pass. Relaunch so the test's own checks still run.
            XCTFail("scenario \(scenario) didn't take; the label reads \(label.exists ? label.label : "nothing")")
            return launch(auth: auth, service: service, gmail: gmail, keepStore: keepStore)
        }
        return app
    }

    /// Lets the fake Gmail's held answers go (its `held` and `arriving-held` modes), and every later one at once.
    static func releaseGmail() {
        post(releaseName)
    }

    /// Opens Bugger without tapping anything that could change the captured UI.
    static func report() {
        post(reportName)
    }

    /// Ends the running app: it quits when asked, which is quicker than XCTest's `terminate()`. Falls back to
    /// `terminate()` if it is still running after a few seconds.
    static func quit(_ app: XCUIApplication) {
        post(quitName)
        if !eventually(within: 5, { app.state == .notRunning }) { app.terminate() }
    }

    /// Ends the shared launch, if one is running, so the next test launches afresh. For a test that failed part
    /// way: a sheet it left up isn't cleared by a scenario switch, and the next test's sheet then never opens.
    static func endLaunch() {
        if let app, app.state != .notRunning { quit(app) }
        app = nil
    }

    /// Release while XCTest holds a finger down; this queue must not wait for the main test actor.
    static func releaseGmail(after delay: TimeInterval) {
        let name = releaseName
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) {
            CFNotificationCenterPostNotification(
                CFNotificationCenterGetDarwinNotifyCenter(), CFNotificationName(name as CFString), nil, nil, true)
        }
    }

    private static func post(_ name: String) {
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(), CFNotificationName(name as CFString), nil, nil, true
        )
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
        eventually(within: timeout) { exists && predicate.evaluate(with: self) }
    }

    /// Whether the element is gone within `timeout`, checked as `appears(within:)` checks.
    @MainActor
    func disappears(within timeout: TimeInterval = 10) -> Bool {
        eventually(within: timeout) { !exists }
    }
}

/// Whether `condition` is true within `timeout`, checked at once and then every tenth of a second, where XCTest's
/// own waits check once a second.
@MainActor
func eventually(within timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while true {
        if condition() { return true }
        if Date() >= deadline { return false }
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
    }
}
