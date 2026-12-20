import XCTest

/// The compose sheet on the fake Google client and the fake Gmail, through the live send service. Each test starts
/// from its own scenario in the shared launch (`SharedApp`). Identifiers are kept in step with `ComposeView.ID` and
/// `MainView`; `fake-gmail-sent` reads `sent=<count>`, the mails the fake Gmail took since the scenario began.
final class ComposeTests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    /// A failed test stops where it failed, often with the sheet up and text in it, which the next test's scenario
    /// switch doesn't take down: on CI run 50584090246 every compose test after one failure then found the sheet
    /// wouldn't open, the retries too. End the launch, so the next test, or the retry, starts from a fresh one.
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

    /// The fake Gmail's sends since the scenario began, as the app shows them.
    @MainActor
    private func sends(_ app: XCUIApplication, are count: Int, within timeout: TimeInterval = 10) -> Bool {
        element(app, "fake-gmail-sent").holds(NSPredicate(format: "label == %@", "sent=\(count)"), within: timeout)
    }

    /// A signed-in app whose store holds the fixture's send-as list, then switched to `gmail` on that store.
    @MainActor
    private func start(gmail: String) -> XCUIApplication {
        let first = SharedApp.start(auth: "signed-in", gmail: "fixture")
        XCTAssertTrue(element(first, "inbox-row-t-lunch").appears(within: 15), "The fixture inbox didn't sync")
        // The send-as listing runs off the sync's path: wait for it, through the picker.
        openCompose(first)
        XCTAssertTrue(fromPicker(first).holds(NSPredicate(format: "label CONTAINS %@", "sam@example.com"), within: 10),
                      "The From picker never showed the default address")
        first.buttons["compose-cancel"].tap()
        XCTAssertTrue(element(first, "compose-view").disappears(within: 5))
        let app = gmail == "fixture" ? first : SharedApp.start(auth: "signed-in", gmail: gmail, keepStore: true)
        XCTAssertTrue(element(app, "inbox-row-t-lunch").appears(within: 15), "The inbox didn't show")
        XCTAssertTrue(element(app, "splash-view").disappears(within: 10), "The splash stayed")
        return app
    }

    @MainActor
    private func openCompose(_ app: XCUIApplication) {
        let button = app.buttons["compose-button"]
        XCTAssertTrue(button.appears(within: 10), "No New Mail button")
        button.tap()
        XCTAssertTrue(element(app, "compose-view").appears(within: 10), "The compose sheet didn't open")
    }

    @MainActor
    private func fromPicker(_ app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(identifier: "compose-from").firstMatch
    }

    @MainActor
    private func type(_ app: XCUIApplication, _ text: String, into id: String) {
        let field = app.textFields[id].exists ? app.textFields[id] : app.textViews[id]
        XCTAssertTrue(field.appears(within: 5), "No field \(id)")
        field.tap()
        field.typeText(text)
    }

    /// Fills a mail to Ada and Bruno, Cc Cleo, Bcc Dev.
    @MainActor
    private func fill(_ app: XCUIApplication) {
        type(app, "ada@example.com, bruno@example.com", into: "compose-to")
        type(app, "cleo@example.com", into: "compose-cc")
        type(app, "dev@example.com", into: "compose-bcc")
        type(app, "Lunch on Friday", into: "compose-subject")
        type(app, "Are we still on for Friday?", into: "compose-body")
    }

    /// The sheet's Send button, scrolled into view. With the body focused and the form scrolled under the keyboard,
    /// iOS can hide the sheet's whole navigation bar, Cancel and Send with it, until the form is scrolled back to its
    /// top. CI's runner shows it (runs 50584090246 and 50588686456): its simulator's languages give text taller
    /// lines, so the form scrolls further, and a simulator with Thai among its languages does the same here. Kyle
    /// would scroll up to find Send, and so does the test. If Send still isn't there, the test attaches what the
    /// sheet holds, so a failure says why.
    @MainActor
    private func sendButton(_ app: XCUIApplication) -> XCUIElement {
        let send = app.buttons["compose-send"]
        for _ in 0..<3 where !send.waitForExistence(timeout: 2) {
            element(app, "compose-view").swipeDown()
        }
        if !send.exists {
            let fields = ["compose-to", "compose-cc", "compose-bcc", "compose-subject", "compose-body"].map { id in
                let field = app.textFields[id].exists ? app.textFields[id] : app.textViews[id]
                return "\(id): exists \(field.exists), value \(String(describing: field.value))"
            }
            let state = XCTAttachment(string: (fields + ["", app.debugDescription]).joined(separator: "\n"))
            state.name = "compose-without-send"
            state.lifetime = .keepAlways
            add(state)
            screenshot(app, "compose-without-send")
        }
        return send
    }

    /// FR-21: the picker lists the fake's primary address and accepted alias, and not its pending alias, with the
    /// primary (the default) chosen.
    @MainActor
    func testFR21ThePickerListsTheVerifiedAddresses() {
        let app = start(gmail: "fixture")
        openCompose(app)
        let picker = fromPicker(app)
        XCTAssertTrue(picker.holds(NSPredicate(format: "label CONTAINS %@", "sam@example.com"), within: 10),
                      "The default address isn't chosen: \(picker.label)")
        let send = app.buttons["compose-send"]
        XCTAssertTrue(send.appears(within: 5), "No Send button")
        XCTAssertFalse(send.isEnabled, "Send is on with no recipient")
        screenshot(app, "compose-empty")

        picker.tap()
        let alias = app.buttons["Sam at Work <sam.alias@example.com>"]
        XCTAssertTrue(alias.appears(within: 5), "The accepted alias isn't in the picker")
        XCTAssertTrue(app.buttons["Sam Tester <sam@example.com>"].exists, "The primary address isn't in the picker")
        XCTAssertFalse(app.buttons["Sam Pending <sam.pending@example.com>"].exists, "The pending alias is in the picker")
        XCTAssertFalse(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "sam.pending")).firstMatch.exists,
                       "The pending alias shows")
        screenshot(app, "compose-from-picker")
        alias.tap()
        XCTAssertTrue(picker.holds(NSPredicate(format: "label CONTAINS %@", "sam.alias@example.com"), within: 5))
    }

    /// FR-24: a new mail goes to the fake Gmail once, and the sheet closes.
    @MainActor
    func testFR24ANewMailIsSent() {
        let app = start(gmail: "fixture")
        XCTAssertTrue(sends(app, are: 0))
        openCompose(app)
        let picker = fromPicker(app)
        XCTAssertTrue(picker.holds(NSPredicate(format: "label CONTAINS %@", "sam@example.com"), within: 10))
        picker.tap()
        app.buttons["Sam at Work <sam.alias@example.com>"].tap()
        fill(app)
        screenshot(app, "compose-filled")

        let send = sendButton(app)
        XCTAssertTrue(send.exists, "No Send button for a complete mail")
        XCTAssertTrue(send.holds(NSPredicate(format: "isEnabled == true"), within: 10), "Send is off for a complete mail")
        send.tap()
        XCTAssertTrue(element(app, "compose-view").disappears(within: 15), "The sheet didn't close after the send")
        XCTAssertTrue(sends(app, are: 1), "The fake Gmail didn't take exactly one mail")
        // Nothing is kept to send again.
        openCompose(app)
        XCTAssertFalse(app.buttons["Continue Draft"].exists, "The sent mail is offered as a draft")
        app.buttons["compose-cancel"].tap()
    }

    /// Gmail's refusal keeps the sheet and its text, and says so.
    @MainActor
    func testAGmailRefusalKeepsTheSheetAndItsText() {
        let app = start(gmail: "api-disabled")
        openCompose(app)
        type(app, "ada@example.com", into: "compose-to")
        type(app, "Lunch on Friday", into: "compose-subject")
        sendButton(app).tap()

        let status = app.staticTexts["compose-status"]
        XCTAssertTrue(status.appears(within: 15), "No message after the refusal")
        XCTAssertTrue(status.label.contains("Gmail refused"), "Got: \(status.label)")
        XCTAssertEqual(app.textFields["compose-subject"].value as? String, "Lunch on Friday")
        screenshot(app, "compose-error")
        app.buttons["compose-cancel"].tap()
        app.buttons["Discard Draft"].tap()
        XCTAssertTrue(element(app, "compose-view").disappears(within: 5))
    }

    /// PILLAR-D45, A: offline, Send says the mail needs a connection, sends nothing and keeps the sheet and the
    /// draft, which survives a relaunch. Back online nothing goes on its own; a new tap sends it once.
    @MainActor
    func testOfflineSendRefusesKeepsTheDraftAndSendsOnlyOnANewTap() {
        var app = start(gmail: "offline")
        openCompose(app)
        XCTAssertTrue(fromPicker(app).holds(NSPredicate(format: "label CONTAINS %@", "sam@example.com"), within: 10))
        fill(app)
        sendButton(app).tap()

        let status = app.staticTexts["compose-status"]
        XCTAssertTrue(status.appears(within: 15), "No message after the offline send")
        XCTAssertTrue(status.label.contains("needs a connection"), "Got: \(status.label)")
        XCTAssertTrue(element(app, "compose-view").exists, "The sheet closed")
        XCTAssertEqual(app.textFields["compose-subject"].value as? String, "Lunch on Friday")
        screenshot(app, "compose-no-connection")

        app.buttons["compose-cancel"].tap()
        let keep = app.buttons["Keep Draft"]
        XCTAssertTrue(keep.appears(within: 5), "Cancel didn't offer to keep the draft")
        keep.tap()
        XCTAssertTrue(element(app, "compose-view").disappears(within: 5))
        XCTAssertTrue(sends(app, are: 0), "The fake Gmail took a mail while offline")

        // A relaunch on the kept store finds the draft.
        SharedApp.quit(app)
        app = SharedApp.launch(auth: "signed-in", gmail: "offline", keepStore: true)
        XCTAssertTrue(element(app, "inbox-row-t-lunch").appears(within: 15))
        XCTAssertTrue(element(app, "splash-view").disappears(within: 10), "The splash stayed")
        app.buttons["compose-button"].tap()
        let carryOn = app.buttons["Continue Draft"]
        XCTAssertTrue(carryOn.appears(within: 5), "The kept draft wasn't offered after the relaunch")
        carryOn.tap()
        XCTAssertTrue(element(app, "compose-view").appears(within: 10))
        XCTAssertEqual(app.textFields["compose-subject"].value as? String, "Lunch on Friday")
        app.buttons["compose-cancel"].tap()
        app.buttons["Keep Draft"].tap()
        XCTAssertTrue(element(app, "compose-view").disappears(within: 5))

        // Online: nothing is sent until Send is tapped again, then exactly once.
        app = SharedApp.start(auth: "signed-in", gmail: "fixture", keepStore: true)
        XCTAssertTrue(element(app, "inbox-row-t-lunch").appears(within: 15))
        XCTAssertTrue(sends(app, are: 0))
        RunLoop.current.run(until: Date().addingTimeInterval(2))
        XCTAssertTrue(sends(app, are: 0, within: 0), "The draft was sent without a tap")
        app.buttons["compose-button"].tap()
        XCTAssertTrue(app.buttons["Continue Draft"].appears(within: 5))
        app.buttons["Continue Draft"].tap()
        let send = app.buttons["compose-send"]
        XCTAssertTrue(send.appears(within: 10))
        send.tap()
        XCTAssertTrue(element(app, "compose-view").disappears(within: 15), "The sheet didn't close after the send")
        XCTAssertTrue(sends(app, are: 1), "The fake Gmail didn't take exactly one mail")
        RunLoop.current.run(until: Date().addingTimeInterval(2))
        XCTAssertTrue(sends(app, are: 1, within: 0), "The mail was sent again")
    }
}
