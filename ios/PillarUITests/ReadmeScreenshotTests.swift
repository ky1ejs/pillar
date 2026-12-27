import XCTest

/// Takes the README's screenshots. `scripts/readme-screenshots` runs it once in light and once in dark, and sets
/// `PILLAR_SCREENSHOT_DIR` (as `TEST_RUNNER_PILLAR_SCREENSHOT_DIR`), the folder the PNGs go in. Without it, as in
/// `scripts/test-ios`, the test is skipped: it checks nothing the other UI tests don't.
///
/// Everything shown is `FakeGmailServer`'s made-up mail. The app runs in a time zone where it is 9:41 now, the time
/// the script puts in the status bar, so the times on screen are the same on every run. Days and dates still move.
final class ReadmeScreenshotTests: XCTestCase {
    private static let directoryVariable = "PILLAR_SCREENSHOT_DIR"

    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testTakeTheReadmeScreenshots() throws {
        guard let path = ProcessInfo.processInfo.environment[Self.directoryVariable], !path.isEmpty else {
            throw XCTSkip("Only scripts/readme-screenshots takes the README's screenshots")
        }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        SharedApp.endLaunch()
        try swipe(in: directory)
        try snoozed(in: directory)
        try reply(in: directory)
        try search(in: directory)
    }

    /// The inbox with a row held part way through an archive swipe. A gesture blocks the test until it ends, so the
    /// script takes this one, when it sees the `.held` file, while the finger is still down.
    @MainActor
    private func swipe(in directory: URL) throws {
        let app = launch(gmail: "recipients")
        defer { app.terminate() }
        let row = element(app, "inbox-row-t-news")
        XCTAssertTrue(row.appears(within: 15), "The inbox didn't sync")
        settle()
        let start = row.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5))
        let end = row.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.5))
        try Data().write(to: directory.appending(path: "inbox-swipe.held"))
        start.press(forDuration: 0, thenDragTo: end, withVelocity: .default, thenHoldForDuration: 8)
        XCTAssertTrue(row.disappears(within: 5), "The swipe didn't archive the row")
    }

    /// The Snoozed list, with three conversations that left the inbox.
    @MainActor
    private func snoozed(in directory: URL) throws {
        let app = launch(gmail: "recipients")
        defer { app.terminate() }
        for (thread, preset) in [("t-lunch", "snooze-one-hour"), ("t-alias", "snooze-tomorrow-morning"),
                                 ("t-garden", "snooze-tomorrow-morning")] {
            let row = element(app, "inbox-row-\(thread)")
            tap(row)
            tap(app.buttons["thread-more-actions"])
            tap(app.buttons["thread-snooze"])
            tap(app.buttons[preset])
            let save = app.buttons["snooze-save"]
            tap(save)
            XCTAssertTrue(save.disappears(within: 5), "The snooze didn't save")
            tap(app.buttons.matching(NSPredicate(format: "identifier == 'BackButton' OR label == 'Inbox'")).firstMatch)
            XCTAssertTrue(row.disappears(within: 5), "\(thread) is still in the inbox")
        }
        tap(app.buttons["inbox-snoozed"])
        XCTAssertTrue(element(app, "snoozed-row-t-garden").appears(within: 5), "The Snoozed list is missing a row")
        try save(app, "snoozed", in: directory)
    }

    /// A reply to mail sent to the alias, which goes from the alias.
    @MainActor
    private func reply(in directory: URL) throws {
        let app = launch(gmail: "fixture")
        defer { app.terminate() }
        tap(element(app, "inbox-row-t-alias"))
        tap(app.buttons["message-reply-m-alias-1"])
        XCTAssertTrue(app.buttons.matching(identifier: "compose-from").firstMatch
            .holds(NSPredicate(format: "value == %@", "sam.alias@example.com")), "The reply isn't from the alias")
        XCTAssertTrue(app.keyboards.firstMatch.appears(within: 5), "The body isn't ready to type in")
        app.typeText("Sending it tonight.")
        try save(app, "reply", in: directory)
    }

    /// All Mail finding a thread that isn't in the inbox.
    @MainActor
    private func search(in directory: URL) throws {
        let app = launch(gmail: "archived")
        defer { app.terminate() }
        XCTAssertTrue(element(app, "inbox-row-t-garden").appears(within: 15), "The inbox didn't sync")
        XCTAssertTrue(element(app, "inbox-row-t-trip").disappears(within: 15), "The thread wasn't archived")
        let field = app.searchFields.firstMatch
        let button = app.buttons.matching(NSPredicate(format: "label == %@", "Search")).firstMatch
        tap(button.exists ? button : field)
        XCTAssertTrue(field.appears(within: 5), "No search field")
        field.typeText("coast")
        let toggle = app.switches["search-all-mail"]
        XCTAssertTrue(toggle.appears(within: 10), "No All Mail switch")
        // The toggle's element spans its label too, and only a tap on the control turns it on.
        let frame = toggle.frame
        app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: frame.maxX - 30, dy: frame.midY)).tap()
        XCTAssertTrue(toggle.holds(NSPredicate(format: "value == '1'"), within: 5), "All Mail didn't turn on")
        XCTAssertTrue(element(app, "search-row-t-trip").appears(within: 10), "All Mail didn't find the archived thread")
        try save(app, "search", in: directory)
    }

    /// The app on made-up mail in US English, in the time zone where it is 9:41 now.
    @MainActor
    private func launch(gmail: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = [
            "--pillar-fake-auth=signed-in", "--pillar-fake-service=ok", "--pillar-fake-gmail=\(gmail)",
            "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
        ]
        let day = 24 * 60
        let minuteNow = Int(Date.now.timeIntervalSince1970 / 60) % day
        var offset = (9 * 60 + 41 - minuteNow + day) % day
        if offset > day / 2 { offset -= day }
        app.launchEnvironment["TZ"] = String(
            format: "GMT%@%02d%02d", offset < 0 ? "-" : "+", abs(offset) / 60, abs(offset) % 60)
        app.launch()
        XCTAssertTrue(element(app, "splash-view").disappears(within: 10), "The splash stayed")
        return app
    }

    @MainActor
    private func element(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any)[id].firstMatch
    }

    @MainActor
    private func tap(_ element: XCUIElement) {
        XCTAssertTrue(element.appears(within: 15), "Nothing to tap: \(element)")
        element.tap()
    }

    /// Lets an animation, an avatar or a search answer finish drawing.
    @MainActor
    private func settle() {
        RunLoop.current.run(until: Date().addingTimeInterval(1.5))
    }

    @MainActor
    private func save(_ app: XCUIApplication, _ name: String, in directory: URL) throws {
        settle()
        try app.screenshot().pngRepresentation.write(to: directory.appending(path: "\(name).png"))
    }
}
