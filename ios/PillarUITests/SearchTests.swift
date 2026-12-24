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
        let attachment = XCTAttachment(screenshot: app.screenshot())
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

    /// Typing finds an inbox thread, its row opens the thread, and back returns to the same results. By default an
    /// archived thread that matches isn't listed (FR-28); with All Mail on it is (FR-29), and the switch is off
    /// again in the next search session.
    @MainActor
    func testSearchFindsInboxMailAndAllMailAddsArchivedMail() {
        let app = SharedApp.start(auth: "signed-in", gmail: "archived")
        XCTAssertTrue(element(app, "inbox-row-t-garden").appears(within: 15), "The fixture inbox didn't sync")
        // The archived thread came in the same transaction as the garden thread, and leaves the inbox once the
        // sync's history replay archives it.
        XCTAssertTrue(element(app, "inbox-row-t-trip").disappears(within: 15), "The thread wasn't archived")

        screenshot(app, "search-idle")
        _ = openSearch(app)
        screenshot(app, "search-active")
        search(app, for: "tulip")
        let garden = element(app, "search-row-t-garden")
        XCTAssertTrue(garden.appears(within: 10), "The inbox thread wasn't found")
        XCTAssertTrue(garden.label.contains("Garden club minutes"), "Got: \(garden.label)")
        XCTAssertFalse(element(app, "root-view").exists, "The inbox list shows beside the results")
        screenshot(app, "search-results")
        garden.tap()
        XCTAssertTrue(element(app, "thread-t-garden").appears(within: 10), "The result didn't open its thread")
        XCTAssertTrue(element(app, "message-body-m-garden-1").appears(within: 10))
        back(app)
        XCTAssertTrue(garden.appears(within: 10), "Back didn't return to the results")
        XCTAssertEqual(app.searchFields.firstMatch.value as? String, "tulip", "The search text changed")

        // FR-28: the archived thread matches, but the default search is over the inbox only.
        search(app, for: "coast")
        XCTAssertTrue(element(app, "search-no-results").appears(within: 10), "No no-results state")
        XCTAssertFalse(element(app, "search-row-t-trip").exists, "The archived thread is in the default search")
        screenshot(app, "search-no-results")

        // FR-29: with All Mail on, it appears, and opens.
        turnOnAllMail(app)
        let trip = element(app, "search-row-t-trip")
        XCTAssertTrue(trip.appears(within: 10), "All Mail didn't find the archived thread")
        XCTAssertTrue(trip.label.contains("Train tickets for the coast"), "Got: \(trip.label)")
        screenshot(app, "search-all-mail")
        trip.tap()
        let body = element(app, "message-body-m-trip-1")
        XCTAssertTrue(body.appears(within: 10), "The archived thread didn't open")
        XCTAssertTrue(body.label.contains("we leave at 8:40"), "Got: \(body.label)")
        back(app)
        XCTAssertTrue(trip.appears(within: 10), "Back didn't return to the All Mail results")

        // A new session starts with the switch off.
        closeSearch(app)
        XCTAssertTrue(element(app, "inbox-row-t-garden").appears(within: 10), "Cancel didn't show the inbox again")
        search(app, for: "coast")
        XCTAssertTrue(element(app, "search-no-results").appears(within: 10), "The new session kept All Mail on")
        XCTAssertEqual(allMail(app).value as? String, "0", "All Mail was remembered")
    }

    /// Clearing the text shows the inbox again.
    @MainActor
    func testClearingTheSearchShowsTheInbox() {
        let app = SharedApp.start(auth: "signed-in", gmail: "fixture")
        XCTAssertTrue(element(app, "inbox-row-t-garden").appears(within: 15))
        search(app, for: "lunch")
        XCTAssertTrue(element(app, "search-row-t-lunch").appears(within: 10), "The lunch thread wasn't found")
        XCTAssertFalse(element(app, "search-row-t-garden").exists, "A thread that doesn't match is listed")
        app.buttons["Clear text"].tap()
        XCTAssertTrue(element(app, "inbox-row-t-garden").appears(within: 10), "Clearing didn't show the inbox")
        XCTAssertFalse(element(app, "search-results").exists)
    }

    /// FR-30: with the fake Gmail offline, on the store an earlier sync left, a search finds a cached thread, and
    /// its row opens the thread.
    @MainActor
    func testSearchFindsCachedMailOffline() {
        let first = SharedApp.start(auth: "signed-in", gmail: "fixture")
        XCTAssertTrue(element(first, "inbox-row-t-garden").appears(within: 15))

        let app = SharedApp.start(auth: "offline", gmail: "offline", keepStore: true)
        XCTAssertTrue(element(app, "inbox-row-t-garden").appears(within: 10), "The cached inbox didn't show")
        search(app, for: "tulip")
        let row = element(app, "search-row-t-garden")
        XCTAssertTrue(row.appears(within: 10), "Offline search didn't find the cached thread")
        screenshot(app, "search-offline")
        row.tap()
        let body = element(app, "message-body-m-garden-1")
        XCTAssertTrue(body.appears(within: 10), "The cached thread didn't open")
        XCTAssertTrue(body.label.contains("the tulip bulbs arrive next week"), "Got: \(body.label)")
    }

    /// FR-29 for mail the phone never held (decision 0070): with All Mail on, the search also asks the fake Gmail,
    /// which finds an archived thread no sync stored; its row opens the thread, fetched whole, and it never enters
    /// the inbox. With All Mail off, it isn't found.
    @MainActor
    func testAllMailFindsAndOpensArchivedMailOnlyGmailHolds() {
        let app = SharedApp.start(auth: "signed-in", gmail: "fixture")
        XCTAssertTrue(element(app, "inbox-row-t-garden").appears(within: 15), "The fixture inbox didn't sync")
        XCTAssertFalse(element(app, "inbox-row-t-pottery").exists, "The archived thread is in the inbox")

        search(app, for: "pottery")
        XCTAssertTrue(element(app, "search-no-results").appears(within: 10), "No no-results state")
        XCTAssertFalse(element(app, "search-row-t-pottery").exists, "Found with All Mail off")

        turnOnAllMail(app)
        let row = element(app, "search-row-t-pottery")
        XCTAssertTrue(row.appears(within: 10), "All Mail didn't find the thread only Gmail holds")
        XCTAssertTrue(row.label.contains("Pottery class moves to Thursday"), "Got: \(row.label)")
        XCTAssertTrue(row.label.contains("Mara Lind"), "Got: \(row.label)")
        screenshot(app, "search-all-mail-gmail")

        row.tap()
        let body = element(app, "message-body-m-pottery-1")
        XCTAssertTrue(body.appears(within: 10), "The thread wasn't fetched and shown")
        XCTAssertTrue(body.label.contains("Bring an apron"), "Got: \(body.label)")
        screenshot(app, "search-gmail-thread")
        back(app)
        XCTAssertTrue(row.appears(within: 10), "Back didn't return to the results")

        closeSearch(app)
        XCTAssertTrue(element(app, "inbox-row-t-garden").appears(within: 10), "Cancel didn't show the inbox again")
        XCTAssertFalse(element(app, "inbox-row-t-pottery").exists, "The fetched thread entered the inbox")
    }

    /// FR-29 and FR-30 with the fake Gmail offline: All Mail keeps the stored results, says they are from this
    /// iPhone only, and shows no error.
    @MainActor
    func testAllMailOfflineKeepsStoredResults() {
        let first = SharedApp.start(auth: "signed-in", gmail: "fixture")
        XCTAssertTrue(element(first, "inbox-row-t-garden").appears(within: 15))

        let app = SharedApp.start(auth: "offline", gmail: "offline", keepStore: true)
        XCTAssertTrue(element(app, "inbox-row-t-garden").appears(within: 10), "The cached inbox didn't show")
        search(app, for: "tulip")
        let row = element(app, "search-row-t-garden")
        XCTAssertTrue(row.appears(within: 10), "Offline search didn't find the cached thread")
        turnOnAllMail(app)
        XCTAssertTrue(element(app, "search-phone-only").appears(within: 10), "No line saying the results are local")
        XCTAssertTrue(row.exists, "The stored result went")
        XCTAssertFalse(element(app, "search-failed").exists, "The search showed as failed")
        XCTAssertEqual(app.alerts.count, 0, "An error was shown as an alert")
        screenshot(app, "search-all-mail-offline")
    }
}
