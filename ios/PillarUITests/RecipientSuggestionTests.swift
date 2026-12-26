import XCTest

/// Compose's recipient suggestions (PILLAR-205) from mail the fake Gmail's `recipients` mode stores: two people named
/// Maya Chen, at `maya@example.com` and `mchen@studio.example.com`, and May Patel at `may@example.com`. Identifiers
/// are kept in step with `ComposeView.ID` and `RecipientSuggestionList.ID`.
final class RecipientSuggestionTests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    /// A failed test can leave the sheet up, which the next test's scenario switch doesn't take down.
    override func tearDown() {
        if let run = testRun, !run.hasSucceeded {
            MainActor.assumeIsolated { SharedApp.endLaunch() }
        }
        super.tearDown()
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
    private func row(_ app: XCUIApplication, _ index: Int) -> XCUIElement {
        app.buttons["compose-suggestion-\(index)"]
    }

    /// After a sync, with the fake Gmail offline, "may" in To lists both Maya Chens and May Patel, each with its full
    /// address, newest mail first, under To and in place of the subject; "studio" lists only the second Maya; a tap
    /// on a row puts its address in To, keeps the cursor there and takes the list away.
    @MainActor
    func testTwoMayaChensShowOfflineWithTheirFullAddresses() {
        let first = SharedApp.start(auth: "signed-in", gmail: "recipients")
        // The recipients' threads are the inbox's 5th to 7th rows, which a List leaves out of the accessibility tree
        // while they are off screen, as t-may was on CI's runner. The first sync writes the whole inbox (one page of
        // up to 100 threads) and the recipient index rows of its messages in one transaction (`MailStore.apply`,
        // decision 0093), so the top row showing means the recipients' mail and its index are stored.
        XCTAssertTrue(element(first, "inbox-row-t-lunch").appears(within: 15), "The recipients mail didn't sync")
        let app = SharedApp.start(auth: "signed-in", gmail: "offline", keepStore: true)
        XCTAssertTrue(element(app, "inbox-row-t-lunch").appears(within: 15), "The stored inbox didn't show")
        XCTAssertTrue(element(app, "splash-view").disappears(within: 10), "The splash stayed")

        let compose = app.buttons["compose-button"]
        XCTAssertTrue(compose.appears(within: 10), "No New Mail button")
        compose.tap()
        let to = app.textFields["compose-to"]
        XCTAssertTrue(to.appears(within: 10), "The compose sheet didn't open")
        to.tap()
        to.typeText("may")

        XCTAssertTrue(row(app, 2).appears(within: 10), "Three suggestions didn't show for \"may\"")
        XCTAssertFalse(row(app, 3).exists, "More than three people match \"may\"")
        // Each row is one button that reads the name, then the full address.
        XCTAssertEqual(row(app, 0).label, "Maya Chen, maya@example.com")
        XCTAssertEqual(row(app, 1).label, "Maya Chen, mchen@studio.example.com")
        XCTAssertEqual(row(app, 2).label, "May Patel, may@example.com")
        XCTAssertFalse(app.textFields["compose-subject"].exists, "The subject shows under the suggestions")
        XCTAssertLessThan(to.frame.maxY, row(app, 0).frame.minY, "The suggestions aren't under To")
        screenshot(app, "suggestions-may")

        to.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 3))
        XCTAssertTrue(row(app, 0).disappears(within: 5), "Clearing the entry left the suggestions")
        XCTAssertTrue(app.textFields["compose-subject"].appears(within: 5), "The subject didn't come back")

        to.typeText("studio")
        XCTAssertTrue(row(app, 0).holds(NSPredicate(format: "label == %@", "Maya Chen, mchen@studio.example.com")),
                      "Got: \(row(app, 0).label)")
        XCTAssertFalse(row(app, 1).exists, "Someone else matches \"studio\"")

        row(app, 0).tap()
        XCTAssertTrue(row(app, 0).disappears(within: 5), "The suggestions stayed after a tap")
        XCTAssertTrue(to.holds(NSPredicate(format: "value == %@", "mchen@studio.example.com, ")),
                      "To reads \(String(describing: to.value))")
        XCTAssertTrue(to.value(forKey: "hasKeyboardFocus") as? Bool ?? false, "To lost the cursor")
        XCTAssertFalse(element(app, "compose-invalid-to").exists, "The picked address isn't taken as one")

        // Next with the list showing moves on to the subject the list covers, and leaves the entry as typed.
        to.typeText("may")
        XCTAssertTrue(row(app, 0).appears(within: 10), "No suggestions for \"may\"")
        app.typeText("\n")
        let subject = app.textFields["compose-subject"]
        XCTAssertTrue(subject.holds(NSPredicate(format: "hasKeyboardFocus == true")),
                      "Next didn't move on to the subject")
        XCTAssertFalse(row(app, 0).exists, "The suggestions stayed after Next")
        XCTAssertEqual(to.value as? String, "mchen@studio.example.com, may")

        app.buttons["compose-cancel"].tap()
        let discard = app.buttons["Discard Draft"]
        if discard.appears(within: 3) { discard.tap() }
        XCTAssertTrue(element(app, "compose-view").disappears(within: 5))
    }

    /// Opens a new mail on the fake Gmail's `recipients` mail with the fake Contacts in `mode`
    /// (`FakeContacts`, `--pillar-fake-contacts=`), and types "may" in To. The launch is ended by the caller.
    @MainActor
    private func typeMay(contacts mode: String) -> XCUIApplication {
        let app = SharedApp.launch(auth: "signed-in", gmail: "recipients", arguments: ["--pillar-fake-contacts=\(mode)"])
        XCTAssertTrue(element(app, "inbox-row-t-lunch").appears(within: 15), "The recipients mail didn't sync")
        let compose = app.buttons["compose-button"]
        XCTAssertTrue(compose.appears(within: 10), "No New Mail button")
        compose.tap()
        let to = app.textFields["compose-to"]
        XCTAssertTrue(to.appears(within: 10), "The compose sheet didn't open")
        to.tap()
        to.typeText("may")
        XCTAssertTrue(row(app, 2).appears(within: 10), "Stored mail's three people didn't show for \"may\"")
        return app
    }

    @MainActor
    private func assertStoredMailsPeople(_ app: XCUIApplication) {
        XCTAssertEqual(row(app, 0).label, "Maya Chen, maya@example.com")
        XCTAssertEqual(row(app, 1).label, "Maya Chen, mchen@studio.example.com")
        XCTAssertEqual(row(app, 2).label, "May Patel, may@example.com")
    }

    @MainActor
    private func closeWithoutKeeping(_ app: XCUIApplication) {
        app.buttons["compose-cancel"].tap()
        let discard = app.buttons["Discard Draft"]
        if discard.appears(within: 3) { discard.tap() }
        XCTAssertTrue(element(app, "compose-view").disappears(within: 5))
        SharedApp.endLaunch()
    }

    /// Contacts never asked (PILLAR-207): the list ends with "Suggest from Contacts"; a tap on it asks, and with the
    /// fake allowing, the row goes and contacts follow stored mail's people, by name, Maya Chen's address once.
    @MainActor
    func testSuggestFromContactsAsksAndAddsContacts() {
        let app = typeMay(contacts: "not-asked")
        let ask = app.buttons["compose-suggest-contacts"]
        XCTAssertTrue(ask.appears(within: 5), "No Suggest from Contacts row")
        XCTAssertFalse(row(app, 3).exists, "Contacts show before they were asked for")
        XCTAssertLessThan(row(app, 2).frame.maxY, ask.frame.minY, "The row isn't at the end of the list")
        screenshot(app, "suggestions-contacts-not-asked")

        ask.tap()
        XCTAssertTrue(ask.disappears(within: 5), "The row stayed once Contacts were allowed")
        XCTAssertTrue(row(app, 3).holds(NSPredicate(format: "label == %@", "Maya Okafor, maya.okafor@example.com")),
                      "No contact after stored mail's people")
        assertStoredMailsPeople(app)
        XCTAssertEqual(row(app, 4).label, "Mayra Lindqvist, mayra.lindqvist@work.example.com")
        XCTAssertEqual(row(app, 5).label, "Mayra Lindqvist, mayra@example.com")
        XCTAssertFalse(row(app, 6).exists, "An address in both shows twice")
        screenshot(app, "suggestions-contacts-allowed")

        row(app, 3).tap()
        XCTAssertTrue(app.textFields["compose-to"].holds(
            NSPredicate(format: "value == %@", "maya.okafor@example.com, ")), "The contact's address isn't in To")
        closeWithoutKeeping(app)
    }

    /// Next from Cc and from Bcc with the list and its "Suggest from Contacts" row showing moves on to the row the
    /// list covers, and leaves the entry as typed.
    @MainActor
    func testNextFromCcAndBccWithTheListShowingMovesOn() {
        let app = typeMay(contacts: "not-asked")
        let copyFields = app.buttons["compose-copy-fields"]
        XCTAssertTrue(copyFields.appears(within: 5), "No Cc/Bcc control")
        app.textFields["compose-to"].typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 3))
        XCTAssertTrue(row(app, 0).disappears(within: 5), "Clearing the entry left the suggestions")
        copyFields.tap()
        for (id, next) in [("compose-cc", "compose-bcc"), ("compose-bcc", "compose-subject")] {
            let field = app.textFields[id]
            XCTAssertTrue(field.appears(within: 5), "No field \(id)")
            if !(field.value(forKey: "hasKeyboardFocus") as? Bool ?? false) { field.tap() }
            XCTAssertTrue(field.holds(NSPredicate(format: "hasKeyboardFocus == true")), "\(id) has no focus")
            app.typeText("may")
            XCTAssertTrue(app.buttons["compose-suggest-contacts"].appears(within: 10), "No list under \(id)")
            app.typeText("\n")
            XCTAssertTrue(app.textFields[next].holds(NSPredicate(format: "hasKeyboardFocus == true")),
                          "Next in \(id) didn't move on to \(next)")
            XCTAssertFalse(row(app, 0).exists, "The suggestions stayed after Next in \(id)")
            XCTAssertEqual(field.value as? String, "may", "\(id) lost its entry")
        }
        closeWithoutKeeping(app)
    }

    /// With the fake denying at the prompt, the row goes and stored mail's people stay as they were, with no message.
    @MainActor
    func testContactsDeniedKeepsStoredMailsPeople() {
        let app = typeMay(contacts: "not-asked-denies")
        let ask = app.buttons["compose-suggest-contacts"]
        XCTAssertTrue(ask.appears(within: 5), "No Suggest from Contacts row")
        ask.tap()
        XCTAssertTrue(ask.disappears(within: 5), "The row stayed once Contacts were denied")
        assertStoredMailsPeople(app)
        XCTAssertFalse(row(app, 3).exists, "Something besides stored mail's people shows")
        XCTAssertFalse(app.alerts.firstMatch.exists, "Denied Contacts showed a message")
        closeWithoutKeeping(app)
    }
}
