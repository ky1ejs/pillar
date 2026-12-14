import XCTest

/// The inbox and thread views on the fake Google client, the fake mail service and the fake Gmail
/// (AppEnvironment's launch arguments, FakeGmailServer's modes). Nothing here reaches Google, Gmail or the service.
/// Identifiers are kept in step with the ones the unit tests pin.
final class InboxTests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    /// These tests launch the app on their own fake Gmail, which a scenario switch can't change, so they don't
    /// share `SharedApp`'s launch. Ending theirs makes the next shared test launch afresh rather than switch an
    /// app launched without the switch.
    override func tearDown() async throws {
        await MainActor.run { XCUIApplication().terminate() }
    }

    @MainActor
    private func launch(auth: String, gmail: String, keepStore: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--pillar-fake-auth=\(auth)", "--pillar-fake-service=ok", "--pillar-fake-gmail=\(gmail)"]
            + (keepStore ? ["--pillar-keep-store"] : [])
        app.launch()
        return app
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

    /// The goal's Done-when check: sign in, sync, see a fixture thread, open it and read its body.
    @MainActor
    func testSignInSyncsAndOpensAFixtureThread() {
        let app = launch(auth: "signed-out", gmail: "fixture")
        let signIn = app.buttons["sign-in-button"]
        XCTAssertTrue(signIn.waitForExistence(timeout: 10))
        signIn.tap()

        let row = element(app, "inbox-row-t-lunch")
        XCTAssertTrue(row.waitForExistence(timeout: 15), "The fixture thread didn't reach the inbox")
        XCTAssertTrue(row.label.contains("Lunch on Friday"), "Got: \(row.label)")
        XCTAssertTrue(row.label.contains("Ada Fernsby, Bruno Quill"), "Got: \(row.label)")
        screenshot(app, "inbox")
        row.tap()

        XCTAssertTrue(element(app, "thread-t-lunch").waitForExistence(timeout: 10), "The thread didn't open")
        let first = element(app, "message-body-m-lunch-1")
        XCTAssertTrue(first.waitForExistence(timeout: 10))
        XCTAssertTrue(first.label.contains("The new place on Elm Street opens at noon."), "Got: \(first.label)")
        // The reply is in the same thread (FR-20); its body is HTML, shown as text.
        let reply = element(app, "message-body-m-lunch-2")
        XCTAssertTrue(reply.exists)
        XCTAssertTrue(reply.label.contains("I'll book a table for three at 12:15."), "Got: \(reply.label)")
        screenshot(app, "thread")
    }

    /// FR-18: a row tapped while a sync is about to put a new thread above it opens the tapped row's thread.
    @MainActor
    func testATapDuringASyncOpensTheTappedThread() {
        let first = launch(auth: "signed-in", gmail: "fixture")
        XCTAssertTrue(element(first, "inbox-row-t-garden").waitForExistence(timeout: 15))
        first.terminate()

        // From the cached inbox. The launch's sync waits 8 seconds, then finds a new thread at the top.
        let app = launch(auth: "signed-in", gmail: "arriving-now", keepStore: true)
        let garden = element(app, "inbox-row-t-garden")
        XCTAssertTrue(garden.waitForExistence(timeout: 10))
        // The row exists under the launch splash, which takes a tap meant for it until it has faded.
        XCTAssertTrue(element(app, "splash-view").waitForNonExistence(timeout: 10), "The splash stayed")
        XCTAssertFalse(element(app, "inbox-row-t-new").exists, "The sync ended before the tap")
        garden.tap()
        XCTAssertTrue(element(app, "thread-t-garden").waitForExistence(timeout: 10), "Another thread opened")

        let back = app.buttons.matching(NSPredicate(format: "identifier == 'BackButton' OR label == 'Inbox'")).firstMatch
        XCTAssertTrue(back.waitForExistence(timeout: 5), "No back button")
        back.tap()
        XCTAssertTrue(element(app, "inbox-row-t-new").waitForExistence(timeout: 15), "The sync didn't land")
        garden.tap()
        XCTAssertTrue(element(app, "thread-t-garden").waitForExistence(timeout: 10), "Another thread opened")
    }

    /// A return from the background starts a sync, which lands a new thread.
    @MainActor
    func testReturningToTheForegroundSyncs() {
        let app = launch(auth: "signed-in", gmail: "arriving")
        XCTAssertTrue(element(app, "inbox-row-t-garden").waitForExistence(timeout: 15))
        // Another app in front sends this one to the background.
        XCUIApplication(bundleIdentifier: "com.apple.Preferences").activate()
        let backgrounded = NSPredicate { _, _ in app.state == .runningBackground || app.state == .runningBackgroundSuspended }
        expectation(for: backgrounded, evaluatedWith: nil)
        waitForExpectations(timeout: 15)
        app.activate()
        XCTAssertTrue(element(app, "inbox-row-t-new").waitForExistence(timeout: 15), "The foreground didn't sync")
    }

    /// Pull to refresh starts a sync, which lands a new thread.
    @MainActor
    func testPullToRefreshSyncs() {
        let app = launch(auth: "signed-in", gmail: "arriving")
        XCTAssertTrue(element(app, "inbox-row-t-garden").waitForExistence(timeout: 15))
        // Only a sync after the launch's brings the new thread, so only the pull's can.
        XCTAssertFalse(element(app, "inbox-row-t-new").exists, "The new thread came before the pull")
        let list = element(app, "root-view")
        let top = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2))
        top.press(forDuration: 0.1, thenDragTo: top.withOffset(CGVector(dx: 0, dy: 400)))
        // The pull's sync, the fake's 3 seconds included, takes about 6 seconds to show here and 3 to 4 times as
        // long on a slow CI runner, so this waits as long as the slow first sync's test does.
        XCTAssertTrue(element(app, "inbox-row-t-new").waitForExistence(timeout: 60), "Pull to refresh didn't sync")
    }

    /// FR-34 and NFR-1: a cached inbox opens with the network down, its threads read, and the cold launch to a
    /// usable inbox is timed.
    @MainActor
    func testACachedInboxOpensAndReadsOffline() throws {
        let first = launch(auth: "signed-in", gmail: "fixture")
        XCTAssertTrue(element(first, "inbox-row-t-garden").waitForExistence(timeout: 15))
        first.terminate()

        let app = XCUIApplication()
        app.launchArguments = [
            "--pillar-fake-auth=offline", "--pillar-fake-service=ok", "--pillar-fake-gmail=offline", "--pillar-keep-store",
        ]
        app.launch()
        let row = element(app, "inbox-row-t-garden")
        XCTAssertTrue(row.waitForExistence(timeout: 10), "The cached inbox didn't show")
        // The app times its own launch, from the process's start to the first frame with threads (LaunchClock),
        // and gives it as the list's accessibility value in Debug builds.
        let list = element(app, "root-view")
        let timed = NSPredicate(format: "value BEGINSWITH %@", "launch-to-inbox-ms=")
        expectation(for: timed, evaluatedWith: list)
        waitForExpectations(timeout: 10)
        let times = (list.value as? String ?? "").replacingOccurrences(of: "launch-to-inbox-ms=", with: "")
            .split(separator: ",")
        XCTAssertEqual(times.count, 2, "Got: \(String(describing: list.value))")
        let report = XCTAttachment(string: """
            cold launch to a usable inbox from cache, Debug build under XCUITest: \(times.first ?? "?") ms from the \
            process's start, \(times.last ?? "?") ms from the app's init (NFR-1 proposes under 1000 ms)
            """)
        report.lifetime = .keepAlways
        add(report)

        XCTAssertTrue(element(app, "inbox-sync-error").waitForExistence(timeout: 10), "No note that Gmail is unreachable")
        screenshot(app, "offline-inbox")
        row.tap()
        let body = element(app, "message-body-m-garden-1")
        XCTAssertTrue(body.waitForExistence(timeout: 10), "The cached thread didn't open")
        XCTAssertTrue(body.label.contains("the tulip bulbs arrive next week"), "Got: \(body.label)")
    }

    /// Criterion 1 and NFR-2 at launch: a cached inbox doesn't wait for the restore, which can wait on Google.
    @MainActor
    func testACachedInboxShowsWhileTheRestoreNeverAnswers() {
        let first = launch(auth: "signed-in", gmail: "fixture")
        XCTAssertTrue(element(first, "inbox-row-t-garden").waitForExistence(timeout: 15))
        first.terminate()

        let app = launch(auth: "restore-hangs", gmail: "fixture", keepStore: true)
        let row = element(app, "inbox-row-t-garden")
        XCTAssertTrue(row.waitForExistence(timeout: 10), "The cached inbox waited for the restore")
        // No sync starts before the restore answers, so nothing says Gmail can't be reached.
        XCTAssertFalse(element(app, "inbox-sync-error").waitForExistence(timeout: 3))
        row.tap()
        let body = element(app, "message-body-m-garden-1")
        XCTAssertTrue(body.waitForExistence(timeout: 10), "The cached thread didn't open")
        XCTAssertTrue(body.label.contains("the tulip bulbs arrive next week"), "Got: \(body.label)")
    }

    @MainActor
    func testTheFirstSyncShowsProgressThenTheInbox() {
        let app = launch(auth: "signed-in", gmail: "slow")
        XCTAssertTrue(element(app, "inbox-first-sync").waitForExistence(timeout: 10), "No first-sync state")
        screenshot(app, "first-sync")
        XCTAssertTrue(element(app, "inbox-row-t-lunch").waitForExistence(timeout: 60))
    }

    @MainActor
    func testAnEmptyInboxSaysSo() {
        let app = launch(auth: "signed-in", gmail: "empty")
        XCTAssertTrue(element(app, "inbox-empty").waitForExistence(timeout: 15), "No empty state")
        screenshot(app, "empty")
    }

    @MainActor
    func testAFailedFirstSyncShowsTheErrorAndRetry() {
        let app = launch(auth: "signed-in", gmail: "offline")
        XCTAssertTrue(element(app, "inbox-failed").waitForExistence(timeout: 15), "No error state")
        XCTAssertTrue(app.buttons["inbox-retry"].exists)
        screenshot(app, "error")
    }

    /// PILLAR-97: Gmail refusing as a project without the Gmail API does reads as the owner's setup step, with
    /// Gmail's codes, and offers no access button.
    @MainActor
    func testADisabledGmailAPISaysSo() {
        let app = launch(auth: "signed-in", gmail: "api-disabled")
        let failed = element(app, "inbox-failed")
        XCTAssertTrue(failed.waitForExistence(timeout: 15), "No error state")
        // The identifier is on the title's label, which the icon and the text share.
        XCTAssertTrue(app.staticTexts["Gmail API Not Enabled"].exists, "The title isn't \"Gmail API Not Enabled\"")
        let explained = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "SERVICE_DISABLED"))
        XCTAssertTrue(explained.firstMatch.exists, "The codes aren't shown")
        XCTAssertFalse(app.buttons["inbox-grant-access"].exists)
        screenshot(app, "gmail-api-disabled")
    }

    /// PILLAR-97: a session whose account left the Gmail scope ungranted syncs nothing, says Pillar wasn't given
    /// access, and its button asks Google again; once granted, the inbox fills.
    @MainActor
    func testMissingGmailAccessAsksGoogleAgainThenSyncs() {
        let app = launch(auth: "gmail-scope-missing", gmail: "fixture")
        let failed = element(app, "inbox-failed")
        XCTAssertTrue(failed.waitForExistence(timeout: 15), "No missing-access state")
        // The identifier is on the title's label, which the icon and the text share.
        XCTAssertTrue(app.staticTexts["Gmail Access Needed"].exists, "The title isn't \"Gmail Access Needed\"")
        let grant = app.buttons["inbox-grant-access"]
        XCTAssertTrue(grant.exists)
        screenshot(app, "gmail-access-needed")
        grant.tap()
        XCTAssertTrue(element(app, "inbox-row-t-lunch").waitForExistence(timeout: 15), "The inbox didn't fill")
    }
}
