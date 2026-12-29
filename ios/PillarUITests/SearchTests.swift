import XCTest

/// The inbox's search on the fake Gmail (FR-28, FR-29, FR-30): it searches the store, so what it finds is what a
/// sync stored. Each test starts from its own scenario in the shared launch (`SharedApp`).
final class SearchTests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    private func element(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any)[id]
    }

    @MainActor
    private func screenshot(_ app: XCUIApplication, _ name: String) {
        attach(app.screenshot(), named: name)
    }

    @MainActor
    private func attach(_ screenshot: XCUIScreenshot, named name: String) {
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    private func openSearch(_ app: XCUIApplication) -> XCUIElement {
        let field = app.searchFields.firstMatch
        let keyboard = app.keyboards.firstMatch
        if !keyboard.exists {
            let button = app.buttons.matching(NSPredicate(format: "label == %@", "Search")).firstMatch
            if button.exists {
                button.tap()
            } else {
                XCTAssertTrue(field.appears(within: 5), "No native search control")
                field.tap()
            }
        }
        XCTAssertTrue(field.appears(within: 5), "No native search field")
        XCTAssertTrue(keyboard.appears(within: 5), "Search didn't open the keyboard")
        return field
    }

    /// Focuses the native search field and types `text` into it, replacing what it held.
    @MainActor
    private func search(_ app: XCUIApplication, for text: String) {
        let field = openSearch(app)
        let clear = app.buttons["Clear text"]
        if clear.exists { clear.tap() }
        field.typeText(text)
    }

    @MainActor
    private func closeSearch(_ app: XCUIApplication) {
        let close = app.buttons["close"]
        XCTAssertTrue(close.holds(NSPredicate(format: "hittable == true"), within: 5), "No hittable search close button")
        close.tap()
        // The inbox rows return before the native field finishes its dismissal.
        XCTAssertTrue(close.disappears(within: 5))
        XCTAssertTrue(app.keyboards.firstMatch.disappears(within: 5))
    }

    @MainActor
    private func back(_ app: XCUIApplication) {
        let back = app.buttons.matching(NSPredicate(format: "identifier == 'BackButton' OR label == 'Inbox'")).firstMatch
        XCTAssertTrue(back.appears(within: 5), "No back button")
        back.tap()
    }

    @MainActor
    private func allMail(_ app: XCUIApplication) -> XCUIElement {
        app.switches["search-all-mail"]
    }

    /// Turns the All Mail switch on. A SwiftUI toggle's element spans its label too, and a tap on its middle, between
    /// the label and the control, toggles nothing, so the tap goes to the control: its own switch element where
    /// there is one, else the toggle's trailing end.
    @MainActor
    private func turnOnAllMail(_ app: XCUIApplication) {
        let toggle = allMail(app)
        XCTAssertTrue(toggle.appears(within: 10), "No All Mail switch")
        XCTAssertEqual(toggle.value as? String, "0", "All Mail was already on")
        let on = NSPredicate(format: "value == '1'")
        let control = toggle.switches.firstMatch
        if control.exists { control.tap() }
        if !toggle.holds(on, within: 2) {
            let frame = toggle.frame
            app.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: frame.maxX - 30, dy: frame.midY)).tap()
        }
        XCTAssertTrue(toggle.holds(on, within: 5), "All Mail didn't turn on: \(toggle.debugDescription)")
    }

    @MainActor
    func testRightSwipeArchivesAndLeftSwipeMovesToTrash() {
        let app = SharedApp.start(auth: "signed-in", gmail: "fixture")
        let lunch = element(app, "inbox-row-t-lunch")
        let news = element(app, "inbox-row-t-news")
        XCTAssertTrue(lunch.appears(within: 15))
        XCTAssertTrue(element(app, "splash-view").disappears(within: 10))
        lunch.swipeRight()
        XCTAssertTrue(lunch.disappears(within: 5))
        XCTAssertTrue(news.exists)
        news.swipeLeft()
        XCTAssertTrue(news.disappears(within: 5))

        search(app, for: "lunch")
        XCTAssertTrue(element(app, "search-no-results").appears(within: 10))
        turnOnAllMail(app)
        XCTAssertTrue(element(app, "search-row-t-lunch").appears(within: 10), "Archive must remain in All Mail")
        search(app, for: "Hollow Lane Gazette")
        let noMatches = app.descendants(matching: .any).matching(
            NSPredicate(format: "label CONTAINS %@", "Nothing in your mail matches.")).firstMatch
        XCTAssertTrue(noMatches.appears(within: 10),
                      "Trash must stay out of All Mail after Gmail answers")
        XCTAssertFalse(element(app, "search-row-t-news").exists)
    }

    @MainActor
    func testSnoozeLeavesInboxSearchAndCanBeCancelledFromAllMail() {
        let app = SharedApp.start(auth: "signed-in", gmail: "fixture")
        XCTAssertTrue(element(app, "inbox-row-t-garden").appears(within: 15))
        search(app, for: "tulip")
        let garden = element(app, "search-row-t-garden")
        XCTAssertTrue(garden.appears(within: 10))
        garden.tap()

        let menu = app.buttons["thread-more-actions"]
        XCTAssertTrue(menu.appears(within: 10))
        menu.tap()
        let snooze = app.buttons["thread-snooze"]
        XCTAssertTrue(snooze.appears(within: 5))
        screenshot(app, "snooze-thread-action")
        snooze.tap()
        let save = app.buttons["snooze-save"]
        XCTAssertTrue(save.appears(within: 5))
        save.tap()
        XCTAssertTrue(save.disappears(within: 5))
        back(app)
        XCTAssertTrue(element(app, "search-no-results").appears(within: 10))
        XCTAssertFalse(garden.exists)

        turnOnAllMail(app)
        XCTAssertTrue(garden.appears(within: 10))
        garden.tap()
        XCTAssertTrue(menu.appears(within: 10))
        menu.tap()
        let cancel = app.buttons["thread-cancel-snooze"]
        XCTAssertTrue(cancel.appears(within: 5))
        screenshot(app, "cancel-snooze-thread-action")
        cancel.tap()
        back(app)

        closeSearch(app)
        XCTAssertTrue(element(app, "inbox-row-t-garden").appears(within: 10))
    }

    @MainActor
    func testGmailSnoozedLabelIsReadOnlyInThreadLabels() {
        let app = SharedApp.start(auth: "signed-in", gmail: "fixture")
        XCTAssertTrue(element(app, "inbox-row-t-garden").appears(within: 15))
        search(app, for: "tulip")
        let garden = element(app, "search-row-t-garden")
        XCTAssertTrue(garden.appears(within: 10))
        garden.tap()

        let menu = app.buttons["thread-more-actions"]
        XCTAssertTrue(menu.appears(within: 10))
        menu.tap()
        let snooze = app.buttons["thread-snooze"]
        XCTAssertTrue(snooze.appears(within: 5))
        snooze.tap()
        let save = app.buttons["snooze-save"]
        XCTAssertTrue(save.appears(within: 5))
        save.tap()
        XCTAssertTrue(save.disappears(within: 5))
        back(app)
        XCTAssertTrue(element(app, "search-no-results").appears(within: 10))

        turnOnAllMail(app)
        XCTAssertTrue(garden.appears(within: 10))
        garden.tap()
        XCTAssertTrue(menu.appears(within: 10))
        menu.tap()
        let labels = app.buttons["thread-labels"]
        XCTAssertTrue(labels.appears(within: 5))
        labels.tap()
        // SwiftUI exposes the disabled submenu item by its title.
        let managedLabel = app.buttons["Snoozed"]
        XCTAssertTrue(managedLabel.appears(within: 5))
        XCTAssertFalse(managedLabel.isEnabled)
        screenshot(app, "gmail-snoozed-label-read-only")
    }

    @MainActor
    func testReportsRedactFocusedSearchAndItsResult() throws {
        try checkSearchReport(query: "lunch", contentID: "search-row-t-lunch", captureName: "results", hasResult: true)
    }

    @MainActor
    func testReportsRedactFocusedSearchWhenNothingMatches() throws {
        try checkSearchReport(query: "zeppelin", contentID: "search-no-results", captureName: "no-results", hasResult: false)
    }

    /// Check the report attachment against the on-screen positions of the native field and, if present, the result.
    @MainActor
    private func checkSearchReport(query: String, contentID: String, captureName: String, hasResult: Bool) throws {
        let app = SharedApp.launch(auth: "signed-in", gmail: "fixture")
        defer { SharedApp.endLaunch() }
        XCTAssertTrue(element(app, "inbox-row-t-garden").appears(within: 15))
        search(app, for: query)
        let content = element(app, contentID)
        XCTAssertTrue(content.appears(within: 10))
        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.isHittable)
        XCTAssertTrue(app.keyboards.firstMatch.exists)
        XCTAssertEqual(field.value as? String, query)
        let appFrame = app.frame
        let regions = hasResult ? [("query", field.frame), ("result", content.frame)] : [("query", field.frame)]
        let source = app.screenshot()
        attach(source, named: "bugger-source-\(captureName)")
        let sourceImage = try XCTUnwrap(source.image.cgImage)

        SharedApp.report()
        XCTAssertTrue(app.textViews.firstMatch.appears(within: 10), "Bugger didn't open")
        let thumbnail = try XCTUnwrap(app.snapshot().thumbnailFrame(width: 120, height: 180))
        app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: thumbnail.midX, dy: thumbnail.midY)).tap()
        XCTAssertTrue(app.navigationBars["Annotate"].appears(within: 10))
        let image = try XCTUnwrap(app.images.allElementsBoundByIndex.first { $0.frame.width > 200 })
        let shot = image.screenshot()
        attach(shot, named: "bugger-attachment-\(captureName)")
        let reportImage = try XCTUnwrap(shot.image.cgImage)
        XCTAssertEqual(Double(reportImage.width) / Double(reportImage.height),
                       Double(sourceImage.width) / Double(sourceImage.height), accuracy: 0.01)
        for (name, region) in regions {
            XCTAssertLessThan(try blackCoverage(in: sourceImage, of: region, on: appFrame), 0.9,
                              "The original \(name) region must visibly differ from the redacted one")
            XCTAssertGreaterThan(try blackCoverage(in: reportImage, of: region, on: appFrame), 0.98,
                                 "Bugger left the \(name) region visible in the \(captureName) attachment")
        }
    }

    /// The annotation view scales the whole scene to fit. Map the original element frame onto its image.
    private func blackCoverage(in image: CGImage, of region: CGRect, on screen: CGRect) throws -> Double {
        XCTAssertFalse(region.isEmpty)
        XCTAssertTrue(screen.contains(region), "The region must be visible when reporting")
        let x = CGFloat(image.width) / screen.width, y = CGFloat(image.height) / screen.height
        let rect = CGRect(x: (region.minX - screen.minX) * x, y: (region.minY - screen.minY) * y,
                          width: region.width * x, height: region.height * y).insetBy(dx: 4, dy: 4)
        let crop = try XCTUnwrap(image.cropping(to: rect))
        return try XCTUnwrap(BlackBars.coverage(in: crop))
    }
}
