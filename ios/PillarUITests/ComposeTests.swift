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
        XCTAssertTrue(fromPicker(first).holds(NSPredicate(format: "value CONTAINS %@", "sam@example.com"), within: 10),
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

    /// The sheet's Send button, which must be on screen as it is, with no scrolling: the sheet's bar never scrolls
    /// away (`ComposeView.header`), and a test that scrolled to find Send would hide that bug if it came back. If
    /// Send isn't there, the test attaches what the sheet holds, so a failure says why.
    @MainActor
    private func sendButton(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        let send = app.buttons["compose-send"]
        let onScreen = send.appears(within: 2) && send.isHittable
        if !onScreen {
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
        XCTAssertTrue(onScreen, "Send isn't on screen", file: file, line: line)
        return send
    }

    /// FR-21: the picker lists the fake's primary address and accepted alias, and not its pending alias, with the
    /// primary (the default) chosen.
    @MainActor
    func testFR21ThePickerListsTheVerifiedAddresses() {
        let app = start(gmail: "fixture")
        openCompose(app)
        let picker = fromPicker(app)
        // The bar holds the address as one element labelled From, and the form has no From row. (The chevron and the
        // one-address and no-address bars are not asserted here.)
        XCTAssertEqual(picker.label, "From")
        XCTAssertFalse(app.staticTexts["From"].exists, "The form still has a From row")
        XCTAssertFalse(app.staticTexts["New Mail"].exists, "The bar still has a title")
        XCTAssertTrue(picker.holds(NSPredicate(format: "value CONTAINS %@", "sam@example.com"), within: 10),
                      "The default address isn't chosen: \(String(describing: picker.value))")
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
        XCTAssertTrue(picker.holds(NSPredicate(format: "value CONTAINS %@", "sam.alias@example.com"), within: 5))
    }

    /// FR-24: a new mail goes to the fake Gmail once, and the sheet closes.
    @MainActor
    func testFR24ANewMailIsSent() {
        let app = start(gmail: "fixture")
        XCTAssertTrue(sends(app, are: 0))
        openCompose(app)
        let picker = fromPicker(app)
        XCTAssertTrue(picker.holds(NSPredicate(format: "value CONTAINS %@", "sam@example.com"), within: 10))
        picker.tap()
        app.buttons["Sam at Work <sam.alias@example.com>"].tap()
        fill(app)
        screenshot(app, "compose-filled")

        let send = sendButton(app)
        XCTAssertTrue(send.holds(NSPredicate(format: "isEnabled == true"), within: 10), "Send is off for a complete mail")
        send.tap()
        XCTAssertTrue(element(app, "compose-view").disappears(within: 15), "The sheet didn't close after the send")
        XCTAssertTrue(sends(app, are: 1), "The fake Gmail didn't take exactly one mail")
        // Nothing is kept to send again.
        openCompose(app)
        XCTAssertFalse(app.buttons["Continue Draft"].exists, "The sent mail is offered as a draft")
        app.buttons["compose-cancel"].tap()
    }

    /// Attaches the next made-up file through the Debug-only hook in the Attach menu, in the sheet's bar, standing in
    /// for the system pickers, which a UI test can't drive reliably.
    @MainActor
    private func attachTestFile(_ app: XCUIApplication) {
        let attach = app.buttons["compose-attach"]
        XCTAssertTrue(attach.appears(within: 5), "No Attach button")
        // In the sheet's bar, so no scroll of the form or keyboard can put it under the bar or out of reach.
        XCTAssertTrue(attach.isHittable, "The Attach button can't be tapped")
        attach.tap()
        // A menu's items may not carry their identifiers into the accessibility tree; the label is the same one.
        let hook = app.buttons.matching(NSPredicate(
            format: "identifier == %@ OR label == %@", "compose-attach-test-file", "Attach Test File")).firstMatch
        if !hook.appears(within: 5) {
            let tree = XCTAttachment(string: app.debugDescription)
            tree.name = "attach-menu-tree"
            tree.lifetime = .keepAlways
            add(tree)
            screenshot(app, "attach-menu")
        }
        XCTAssertTrue(hook.exists, "No Debug attach hook in the Attach menu")
        hook.tap()
    }

    /// FR-24: a new mail with two attachments shows a row for each with its name and size, a row can be removed, and
    /// the fake Gmail receives the attachments with their bytes, types and names, the non-ASCII one included.
    @MainActor
    func testFR24ANewMailWithTwoAttachmentsIsSentWithTheirBytes() throws {
        let app = start(gmail: "fixture")
        openCompose(app)
        XCTAssertTrue(fromPicker(app).holds(NSPredicate(format: "value CONTAINS %@", "sam@example.com"), within: 10))
        type(app, "ada@example.com", into: "compose-to")
        type(app, "Spring fair", into: "compose-subject")
        type(app, "The notes and the hall plan.", into: "compose-body")
        attachTestFile(app)
        attachTestFile(app)
        let notes = element(app, "compose-attachment-0")
        let plan = element(app, "compose-attachment-1")
        XCTAssertTrue(plan.appears(within: 5), "The second attachment has no row")
        XCTAssertTrue(notes.label.contains("Café notes.txt"), "Got: \(notes.label)")
        XCTAssertTrue(plan.label.contains("Hall plan.png"), "Got: \(plan.label)")
        XCTAssertTrue(plan.label.contains("KB") || plan.label.contains("bytes"), "No size: \(plan.label)")
        XCTAssertFalse(app.keyboards.firstMatch.exists, "The keyboard stayed over the attachments")
        screenshot(app, "compose-two-attachments")

        app.buttons["compose-remove-attachment-1"].tap()
        XCTAssertTrue(plan.disappears(within: 5), "The removed attachment's row stayed")
        attachTestFile(app)
        XCTAssertTrue(plan.appears(within: 5))

        sendButton(app).tap()
        XCTAssertTrue(element(app, "compose-view").disappears(within: 15), "The sheet didn't close after the send")
        XCTAssertTrue(sends(app, are: 1), "The fake Gmail didn't take exactly one mail")
        let value = try XCTUnwrap(element(app, "fake-gmail-sent").value as? String)
        let raw = try XCTUnwrap(value.split(separator: " ", maxSplits: 1).last
            .flatMap { Data(base64Encoded: String($0)) }.flatMap { String(data: $0, encoding: .utf8) })
        let mail = try XCTUnwrap(SentMail(raw))
        XCTAssertEqual(mail.attachments.map(\.filename), ["Café notes.txt", "Hall plan.png"])
        XCTAssertEqual(mail.attachments.map(\.mimeType), ["text/plain", "image/png"])
        XCTAssertEqual(mail.attachments.first?.data, FixtureBytes.notes)
        XCTAssertEqual(mail.attachments.last?.data, FixtureBytes.logo)
        XCTAssertEqual(mail.body, "The notes and the hall plan.")
    }

    /// FR-24: Send and Cancel stay on screen, with no scrolling, while the body is typed at larger text sizes:
    /// Extra Extra Large, the slider's second step above the default, and an accessibility size, and the sending
    /// address keeps enough room to read at each (PILLAR-213). Each size is its own
    /// launch, since UIKit reads the size from the launch arguments; the last is ended so later tests start at the
    /// default size.
    @MainActor
    func testFR24SendAndCancelStayWhileTypingAtLargeTextSizes() {
        defer { SharedApp.endLaunch() }
        // A picked address of 49 characters, at the default size, two large ones and the largest.
        for size in ["UICTContentSizeCategoryL", "UICTContentSizeCategoryXXL", "UICTContentSizeCategoryAccessibilityL",
                     "UICTContentSizeCategoryAccessibilityXXXL"] {
            SharedApp.endLaunch()
            let app = SharedApp.launch(auth: "signed-in", gmail: "long-address",
                                       arguments: ["-UIPreferredContentSizeCategoryName", size])
            XCTAssertTrue(element(app, "inbox-row-t-lunch").appears(within: 15), "The inbox didn't show at \(size)")
            XCTAssertTrue(element(app, "splash-view").disappears(within: 10), "The splash stayed at \(size)")
            openCompose(app)
            let from = fromPicker(app)
            let long = "samantha.tester.with.a.very.long.name@example.com"
            XCTAssertTrue(from.holds(NSPredicate(format: "value == %@", long), within: 10),
                          "The long address isn't picked at \(size): \(String(describing: from.value))")
            fill(app)
            XCTAssertTrue(app.keyboards.firstMatch.exists, "The keyboard went at \(size)")
            screenshot(app, "compose-typing-\(size)")
            let cancel = app.buttons["compose-cancel"]
            let send = sendButton(app)
            XCTAssertTrue(cancel.exists && cancel.isHittable, "Cancel isn't on screen while typing at \(size)")
            XCTAssertTrue(from.isHittable, "The address isn't on screen at \(size)")
            let window = app.windows.firstMatch.frame
            XCTAssertLessThanOrEqual(send.frame.maxX, window.maxX, "Send is off the bar at \(size)")
            // The bar's width inside its margins, from Cancel's start to Send's end. The sheet can be narrower than
            // the window, so the window is no measure of it.
            let bar = send.frame.maxX - cancel.frame.minX
            if size.contains("Accessibility") {
                // PILLAR-213: beside the buttons the address had room for one character (`s… ⌄`). It is on its own
                // line under Cancel and Send instead, across most of the bar, so its start and its domain's end show.
                XCTAssertGreaterThanOrEqual(from.frame.minY, cancel.frame.maxY - 1,
                                            "The address isn't under Cancel at \(size)")
                XCTAssertGreaterThanOrEqual(from.frame.minY, send.frame.maxY - 1, "The address isn't under Send at \(size)")
                XCTAssertGreaterThanOrEqual(from.frame.width, bar * 0.75,
                                            "The address has \(from.frame.width) pt of the bar's \(bar) at \(size)")
                // The buttons keep the bar's margin and a gap between Cancel and Attach, even at the largest size.
                let attach = app.buttons["compose-attach"].frame
                let sheet = element(app, "compose-view").frame
                XCTAssertGreaterThanOrEqual(cancel.frame.minX - sheet.minX, 19, "Cancel is past the margin at \(size)")
                XCTAssertGreaterThanOrEqual(sheet.maxX - send.frame.maxX, 19, "Send is past the margin at \(size)")
                XCTAssertGreaterThanOrEqual(attach.minX - cancel.frame.maxX, 4, "Cancel touches Attach at \(size)")
            } else {
                // The address sits between them, on their line, and pushes neither off the bar.
                XCTAssertLessThanOrEqual(cancel.frame.maxX, from.frame.minX + 1, "The address overlaps Cancel at \(size)")
                XCTAssertLessThanOrEqual(from.frame.maxX, send.frame.minX + 1, "The address overlaps Send at \(size)")
                XCTAssertGreaterThanOrEqual(from.frame.width, bar / 3,
                                            "The address has \(from.frame.width) pt of the bar's \(bar) at \(size)")
            }
            cancel.tap()
            let discard = app.buttons["Discard Draft"]
            XCTAssertTrue(discard.appears(within: 5), "Cancel didn't offer to discard the draft at \(size)")
            discard.tap()
            XCTAssertTrue(element(app, "compose-view").disappears(within: 5))
        }
    }

    /// The address is one element: "From" to VoiceOver with the address as its value.
    @MainActor
    func testTheFromAddressReadsAsFromWithTheAddressAsItsValue() {
        let app = start(gmail: "fixture")
        openCompose(app)
        let from = fromPicker(app)
        XCTAssertTrue(from.holds(NSPredicate(format: "value == %@", "sam@example.com"), within: 10),
                      "Got: \(String(describing: from.value))")
        XCTAssertEqual(from.label, "From")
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
        XCTAssertTrue(fromPicker(app).holds(NSPredicate(format: "value CONTAINS %@", "sam@example.com"), within: 10))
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
        XCTAssertTrue(app.staticTexts["Carry on with your unsent mail?"].exists)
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
