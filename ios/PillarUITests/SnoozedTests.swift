import XCTest

final class SnoozedTests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    /// The system's More Actions menu snoozes; then the row in Snoozed must open.
    @MainActor
    func testASnoozedConversationOpens() {
        let app = SharedApp.start(auth: "signed-in", gmail: "fixture")
        schedule("t-garden", in: app, preset: "snooze-one-hour")
        openSnoozed(app)
        let row = element(app, "snoozed-row-t-garden")
        XCTAssertTrue(row.appears(within: 10))
        row.tap()
        XCTAssertTrue(element(app, "thread-t-garden").appears(within: 10), "The snoozed conversation didn't open")
    }

    @MainActor
    func testOfflineSchedulesAreSortedRescheduledAndRestored() {
        let fixture = SharedApp.start(auth: "signed-in", gmail: "fixture")
        XCTAssertTrue(element(fixture, "inbox-row-t-lunch").appears(within: 15))
        let app = SharedApp.start(auth: "signed-in", gmail: "offline", keepStore: true)

        schedule("t-lunch", in: app, preset: "snooze-tomorrow-morning", capture: "snooze-picker")
        schedule("t-news", in: app, preset: "snooze-one-hour")
        openSnoozed(app)
        let lunch = element(app, "snoozed-row-t-lunch")
        let news = element(app, "snoozed-row-t-news")
        XCTAssertTrue(lunch.appears(within: 5))
        XCTAssertTrue(news.appears(within: 5))
        XCTAssertLessThan(news.frame.minY, lunch.frame.minY)
        screenshot(app, "snoozed-list")

        menu(for: "t-news", in: app).tap()
        app.buttons["snoozed-reschedule"].tap()
        selectAndSave("snooze-tomorrow-morning", in: app)
        XCTAssertTrue(eventually(within: 5) { lunch.frame.minY < news.frame.minY },
                      "Equal return times should sort by thread ID")

        menu(for: "t-lunch", in: app).tap()
        let cancel = app.buttons["snoozed-cancel"]
        XCTAssertTrue(cancel.appears(within: 5))
        screenshot(app, "snoozed-cancel")
        cancel.tap()
        XCTAssertTrue(lunch.disappears(within: 5))
        XCTAssertTrue(news.exists)
        back(app)
        XCTAssertTrue(element(app, "inbox-row-t-lunch").appears(within: 5))
        XCTAssertFalse(element(app, "inbox-row-t-news").exists)
    }

    @MainActor
    func testCustomReturnDateRetainsTheSelectedMinuteWhenReopened() throws {
        let app = SharedApp.start(auth: "signed-in", gmail: "fixture")
        let inboxRow = element(app, "inbox-row-t-lunch")
        XCTAssertTrue(inboxRow.appears(within: 15))
        inboxRow.tap()
        app.buttons["thread-more-actions"].tap()
        app.buttons["thread-snooze"].tap()

        let picker = app.datePickers.firstMatch
        let dateControl = picker.buttons.firstMatch
        XCTAssertTrue(dateControl.appears(within: 5))
        dateControl.tap()
        let selected = Date.now.addingTimeInterval(3600)
        let custom = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: 1, to: selected))
        // The calendar opens on the selected date's month, and the day after it can be in the next one.
        if !Calendar.current.isDate(custom, equalTo: selected, toGranularity: .month) {
            app.buttons["Next Month"].tap()
            // Until the old month has gone, the new one's days can't be tapped.
            let oldDay = app.buttons.matching(NSPredicate(
                format: "label CONTAINS[c] %@",
                selected.formatted(.dateTime.month(.wide).day())
            )).firstMatch
            XCTAssertTrue(oldDay.disappears(within: 5))
        }
        let calendarDay = app.buttons.matching(NSPredicate(
            format: "label CONTAINS[c] %@",
            custom.formatted(.dateTime.month(.wide).day())
        )).firstMatch
        XCTAssertTrue(calendarDay.appears(within: 5))
        calendarDay.tap()
        let save = app.buttons["snooze-save"]
        if !save.isHittable { app.staticTexts["Return to Inbox"].tap() }
        save.tap()
        XCTAssertTrue(save.disappears(within: 5))
        back(app)
        openSnoozed(app)

        let plannedDate = custom.formatted(date: .abbreviated, time: .shortened)
        let row = element(app, "snoozed-row-t-lunch")
        XCTAssertTrue(row.holds(NSPredicate(format: "label CONTAINS[c] %@", plannedDate)))
        menu(for: "t-lunch", in: app).tap()
        app.buttons["snoozed-reschedule"].tap()
        XCTAssertTrue(picker.appears(within: 5))
        let savedTime = custom.formatted(.dateTime.hour().minute())
        XCTAssertTrue(eventually(within: 5) {
            picker.buttons.allElementsBoundByIndex.contains {
                [$0.label, $0.value as? String ?? ""].contains { $0.contains(savedTime) }
            }
        })
    }

    @MainActor
    func testDelayedGmailReplyKeepsLatestLocalScheduleThenCancellation() {
        let fixture = SharedApp.start(auth: "signed-in", gmail: "fixture")
        XCTAssertTrue(element(fixture, "inbox-row-t-lunch").appears(within: 15))
        let app = SharedApp.start(auth: "signed-in", gmail: "snooze-mutation-held", keepStore: true)

        schedule("t-lunch", in: app, preset: "snooze-one-hour")
        let mutations = element(app, "fake-gmail-snooze-mutations")
        XCTAssertTrue(mutations.holds(NSPredicate(format: "label == %@", "snoozes=1/0")))
        openSnoozed(app)
        let row = element(app, "snoozed-row-t-lunch")
        XCTAssertTrue(row.appears(within: 5))
        menu(for: "t-lunch", in: app).tap()
        app.buttons["snoozed-reschedule"].tap()
        selectAndSave("snooze-tomorrow-morning", in: app)
        menu(for: "t-lunch", in: app).tap()
        app.buttons["snoozed-cancel"].tap()
        XCTAssertTrue(row.disappears(within: 5))
        back(app)
        XCTAssertTrue(element(app, "inbox-row-t-lunch").appears(within: 5))

        SharedApp.releaseGmail()
        XCTAssertTrue(mutations.holds(NSPredicate(format: "label == %@", "snoozes=2/2")))
        XCTAssertTrue(element(app, "inbox-row-t-lunch").appears(within: 5))
        openSnoozed(app)
        XCTAssertTrue(element(app, "snoozed-empty").appears(within: 5))
        XCTAssertFalse(row.exists)
    }

    @MainActor
    func testSnoozedReportRedactsRows() throws {
        let app = SharedApp.launch(auth: "signed-in", gmail: "fixture")
        defer { SharedApp.endLaunch() }
        schedule("t-lunch", in: app, preset: "snooze-one-hour")
        openSnoozed(app)
        XCTAssertTrue(element(app, "snoozed-row-t-lunch").appears(within: 5))
        let visibleRow = try XCTUnwrap(BlackBars.longestRun(in: app.screenshot().image))
        let report = try reportScreenshot(app, named: "snoozed-report-redacted")
        XCTAssertGreaterThan(try XCTUnwrap(BlackBars.longestRun(in: report)), visibleRow + 0.20)
    }

    @MainActor
    func testSnoozePickerReportShowsPickerWhileThreadIsCovered() throws {
        let app = SharedApp.launch(auth: "signed-in", gmail: "fixture")
        defer { SharedApp.endLaunch() }
        let row = element(app, "inbox-row-t-lunch")
        XCTAssertTrue(row.appears(within: 15))
        row.tap()
        let more = app.buttons["thread-more-actions"]
        XCTAssertTrue(more.appears(within: 5))
        more.tap()
        app.buttons["thread-snooze"].tap()
        XCTAssertTrue(app.buttons["snooze-save"].appears(within: 5))
        let screen = app.frame
        let picker = app.collectionViews.containing(.button, identifier: "snooze-tomorrow-morning").firstMatch.frame
        let report = try XCTUnwrap(reportScreenshot(app, named: "snooze-picker-report").cgImage)
        XCTAssertLessThan(try XCTUnwrap(BlackBars.longestRun(in: report, inside: picker, on: screen)), 0.3)
    }

    @MainActor
    private func reportScreenshot(_ app: XCUIApplication, named name: String) throws -> UIImage {
        SharedApp.report()
        XCTAssertTrue(app.textViews.firstMatch.appears(within: 10), "Bugger didn't open")
        let thumbnail = try XCTUnwrap(app.snapshot().thumbnailFrame(width: 120, height: 180))
        app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: thumbnail.midX, dy: thumbnail.midY)).tap()
        XCTAssertTrue(app.navigationBars["Annotate"].appears(within: 10))
        let image = try XCTUnwrap(app.images.allElementsBoundByIndex.first { $0.frame.width > 200 })
        let capture = image.screenshot()
        let attachment = XCTAttachment(screenshot: capture)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        return capture.image
    }

    @MainActor
    private func element(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any)[id].firstMatch
    }

    @MainActor
    private func menu(for threadID: String, in app: XCUIApplication) -> XCUIElement {
        let menu = app.buttons["snoozed-actions-\(threadID)"]
        XCTAssertTrue(menu.appears(within: 5))
        return menu
    }

    @MainActor
    private func schedule(_ threadID: String, in app: XCUIApplication, preset: String, capture: String? = nil) {
        let inboxRow = element(app, "inbox-row-\(threadID)")
        XCTAssertTrue(inboxRow.appears(within: 15))
        inboxRow.tap()
        let more = app.buttons["thread-more-actions"]
        XCTAssertTrue(more.appears(within: 5))
        more.tap()
        app.buttons["thread-snooze"].tap()
        if let capture {
            XCTAssertTrue(app.buttons["snooze-save"].appears(within: 5))
            screenshot(app, capture)
        }
        selectAndSave(preset, in: app)
        back(app)
        XCTAssertTrue(inboxRow.disappears(within: 5))
    }

    @MainActor
    private func selectAndSave(_ preset: String, in app: XCUIApplication) {
        let choice = app.buttons[preset]
        XCTAssertTrue(choice.appears(within: 5))
        choice.tap()
        let save = app.buttons["snooze-save"]
        save.tap()
        XCTAssertTrue(save.disappears(within: 5))
    }

    @MainActor
    private func openSnoozed(_ app: XCUIApplication) {
        let button = app.buttons["inbox-snoozed"]
        XCTAssertTrue(button.appears(within: 5))
        button.tap()
        XCTAssertTrue(app.navigationBars["Snoozed"].appears(within: 5))
    }

    @MainActor
    private func back(_ app: XCUIApplication) {
        let button = app.buttons.matching(NSPredicate(format: "identifier == 'BackButton' OR label == 'Inbox'")).firstMatch
        XCTAssertTrue(button.appears(within: 5))
        button.tap()
    }

    @MainActor
    private func screenshot(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
