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

    /// The compose field `id`, a text field or, for the message, a text view.
    @MainActor
    private func field(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.textFields[id].exists ? app.textFields[id] : app.textViews[id]
    }

    /// The chips of recipient field `name` ("to", "cc" or "bcc"), in order, each read as the address VoiceOver reads
    /// as its value (PILLAR-208), and the chip elements themselves.
    @MainActor
    private func chips(_ app: XCUIApplication, _ name: String) -> [String] {
        chipElements(app, name).compactMap { $0.value as? String }
    }

    @MainActor
    private func chipElements(_ app: XCUIApplication, _ name: String) -> [XCUIElement] {
        Array((0..<12).lazy.map { app.descendants(matching: .any)["compose-\(name)-chip-\($0)"] }.prefix { $0.exists })
    }

    /// PILLAR-204: a new mail opens with the keyboard up and the cursor in To.
    @MainActor
    func testANewMailOpensWithTheCursorInTo() {
        let app = start(gmail: "fixture")
        openCompose(app)
        XCTAssertTrue(field(app, "compose-to").holds(NSPredicate(format: "hasKeyboardFocus == true"), within: 5),
                      "To has no keyboard focus on open")
        XCTAssertTrue(app.keyboards.firstMatch.appears(within: 5), "No keyboard on open")
        discardCompose(app)
    }

    /// PILLAR-204: Next walks To, Subject and Message with Cc and Bcc hidden, and To, Cc, Bcc, Subject and Message
    /// with them shown, and keeps what was typed. Return in the message adds a line and stays there.
    @MainActor
    func testNextMovesThroughTheVisibleFieldsAndKeepsWhatWasTyped() {
        let app = start(gmail: "fixture")
        openCompose(app)
        func focused(_ id: String) {
            XCTAssertTrue(field(app, id).holds(NSPredicate(format: "hasKeyboardFocus == true"), within: 5),
                          "\(id) has no focus")
            XCTAssertTrue(id == "compose-body" || app.keyboards.buttons["Next"].exists
                          || app.keyboards.buttons["next"].exists, "The return key in \(id) doesn't read next")
        }
        focused("compose-to")
        app.typeText("ada@example.com")
        field(app, "compose-to").coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.5))
            .withOffset(CGVector(dx: 40, dy: 0)).tap()
        app.typeText("\n")
        focused("compose-subject")
        app.typeText("Lunch\n")
        focused("compose-body")
        app.typeText("one\ntwo")
        focused("compose-body")
        XCTAssertEqual(field(app, "compose-body").value as? String, "one\ntwo")
        XCTAssertEqual(field(app, "compose-subject").value as? String, "Lunch")

        let summary = app.buttons["compose-to-summary"]
        XCTAssertTrue(summary.appears(within: 5), "To didn't collapse to its summary")
        XCTAssertEqual(summary.value as? String, "ada@example.com", "To lost its text")
        summary.tap()
        focused("compose-to")
        // The Cc/Bcc control only opens the rows; Next in To is what moves on to Cc.
        copyFieldsControl(app).tap()
        focused("compose-cc")
        app.typeText("cleo@example.com\n")
        focused("compose-bcc")
        XCTAssertEqual(chips(app, "cc"), ["cleo@example.com"])
        app.typeText("dev@example.com\n")
        focused("compose-subject")
        XCTAssertEqual(chips(app, "bcc"), ["dev@example.com"])
        // Back in To, with Cc and Bcc filled so they stay shown: Next goes to Cc, and To keeps its address.
        summary.tap()
        focused("compose-to")
        app.typeText("\n")
        focused("compose-cc")
        XCTAssertEqual(chips(app, "cc"), ["cleo@example.com"], "Cc lost its address")
        app.typeText("\n")
        focused("compose-bcc")
        XCTAssertEqual(chips(app, "bcc"), ["dev@example.com"], "Bcc lost its address")
        app.typeText("\n")
        focused("compose-subject")
        app.typeText("\n")
        focused("compose-body")
        XCTAssertEqual(app.buttons["compose-to-summary"].value as? String, "ada@example.com")
        discardCompose(app)
    }

    /// PILLAR-204: Next with an address selected in To, as a double-tap selects it, keeps the address and moves on.
    @MainActor
    func testNextWithToSelectedKeepsItsAddress() {
        let app = start(gmail: "fixture")
        openCompose(app)
        let to = field(app, "compose-to")
        XCTAssertTrue(to.holds(NSPredicate(format: "hasKeyboardFocus == true"), within: 5), "To has no focus")
        app.typeText("ada@example.com")
        to.doubleTap()
        app.typeText("\n")
        XCTAssertTrue(field(app, "compose-subject").holds(NSPredicate(format: "hasKeyboardFocus == true"), within: 5),
                      "Next didn't move on to the subject")
        let summary = app.buttons["compose-to-summary"]
        XCTAssertTrue(summary.appears(within: 5), "To didn't collapse to its summary")
        XCTAssertEqual(summary.value as? String, "ada@example.com", "To lost its address")
        discardCompose(app)
    }

    /// Fills a mail to Ada and Bruno, Cc Cleo, Bcc Dev, opening the Cc and Bcc rows with the Cc/Bcc control.
    @MainActor
    private func fill(_ app: XCUIApplication) {
        type(app, "ada@example.com, bruno@example.com", into: "compose-to")
        copyFieldsControl(app).tap()
        type(app, "cleo@example.com", into: "compose-cc")
        type(app, "dev@example.com", into: "compose-bcc")
        type(app, "Lunch on Friday", into: "compose-subject")
        type(app, "Are we still on for Friday?", into: "compose-body")
    }

    /// The Cc/Bcc control at the To row's trailing edge.
    @MainActor
    private func copyFieldsControl(_ app: XCUIApplication) -> XCUIElement {
        let control = app.buttons["compose-copy-fields"]
        XCTAssertTrue(control.appears(within: 5), "No Cc/Bcc control")
        return control
    }

    /// Cancels the sheet, discarding its draft if it asks.
    @MainActor
    private func discardCompose(_ app: XCUIApplication) {
        app.buttons["compose-cancel"].tap()
        let discard = app.buttons["Discard Draft"]
        if discard.appears(within: 3) { discard.tap() }
        XCTAssertTrue(element(app, "compose-view").disappears(within: 5), "The sheet didn't close")
    }

    /// Launches the app afresh at text size `size` on the fixture, with the inbox showing.
    @MainActor
    private func launch(size: String) -> XCUIApplication {
        SharedApp.endLaunch()
        let app = SharedApp.launch(auth: "signed-in", gmail: "fixture",
                                   arguments: ["-UIPreferredContentSizeCategoryName", size])
        XCTAssertTrue(element(app, "inbox-row-t-lunch").appears(within: 15), "The inbox didn't show at \(size)")
        XCTAssertTrue(element(app, "splash-view").disappears(within: 10), "The splash stayed at \(size)")
        return app
    }

    /// The top of what covers the sheet's bottom: the keyboard's suggestion bar where it has one, which XCTest
    /// doesn't count in the keyboard's frame, or the keyboard itself.
    @MainActor
    private func visibleBottom(_ app: XCUIApplication, _ keyboard: XCUIElement) -> CGFloat {
        let bars = app.scrollViews.allElementsBoundByIndex.filter {
            $0.frame.width > 0 && abs($0.frame.maxY - keyboard.frame.minY) < 1
        }
        return bars.map(\.frame.minY).min() ?? keyboard.frame.minY
    }

    /// From the top of the To row to the bottom of the subject row, with the keyboard up in To.
    @MainActor
    private func toAndSubjectHeight(_ app: XCUIApplication) -> CGFloat {
        type(app, "ada@example.com", into: "compose-to")
        XCTAssertTrue(app.keyboards.firstMatch.appears(within: 5), "The keyboard isn't up")
        let to = element(app, "compose-to-row")
        let subject = element(app, "compose-subject-row")
        XCTAssertTrue(to.appears(within: 5) && subject.exists, "No To or subject row")
        return subject.frame.maxY - to.frame.minY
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

    /// A `mailto:` link opens compose filled in. With a mail being written, that mail is kept and offered first.
    @MainActor
    func testAMailtoLinkOpensComposeFilledIn() throws {
        let app = start(gmail: "fixture")
        // `open` relaunches the app on the link, which `SharedApp` doesn't count, so end that launch after.
        defer { SharedApp.endLaunch() }
        app.open(try XCTUnwrap(URL(string: "mailto:ada@example.com?subject=Spring%20fair&body=Hello")))
        // No field has the cursor, so To shows as its summary.
        let to = app.buttons["compose-to-summary"]
        XCTAssertTrue(to.holds(NSPredicate(format: "value == %@", "ada@example.com"), within: 10), "To wasn't filled in")
        XCTAssertEqual(app.textFields["compose-subject"].value as? String, "Spring fair")
        type(app, " there", into: "compose-body")

        // Through the system, which hands it to the running app.
        XCUIDevice.shared.system.open(try XCTUnwrap(URL(string: "mailto:bruno@example.com")))
        let discard = app.buttons["Discard Draft"]
        XCTAssertTrue(discard.appears(within: 10), "The kept draft wasn't offered")
        discard.tap()
        XCTAssertTrue(to.holds(NSPredicate(format: "value == %@", "bruno@example.com"), within: 10),
                      "The second link didn't open")
        app.buttons["compose-cancel"].tap()
        XCTAssertTrue(element(app, "compose-view").disappears(within: 5), "An untouched link's mail asked to be kept")
    }

    /// Opens `link` through the system, which hands it to the running app.
    @MainActor
    private func openLink(_ link: String) throws {
        XCUIDevice.shared.system.open(try XCTUnwrap(URL(string: link)))
    }

    @MainActor
    private func composeIsTo(_ app: XCUIApplication, _ address: String) -> Bool {
        app.buttons["compose-to-summary"].holds(NSPredicate(format: "value == %@", address), within: 10)
    }

    /// A link closes Settings, and one that arrives with the kept-draft dialog up takes the dialog over.
    @MainActor
    func testAMailtoLinkOpensOverSettingsAndTheDraftDialog() throws {
        let app = start(gmail: "fixture")
        app.buttons["settings-button"].tap()
        XCTAssertTrue(element(app, "sign-out-button").appears(within: 10), "Settings didn't open")
        try openLink("mailto:ada@example.com")
        XCTAssertTrue(composeIsTo(app, "ada@example.com"), "The link didn't open over Settings")

        type(app, "Hello", into: "compose-body")
        app.buttons["compose-cancel"].tap()
        app.buttons["Keep Draft"].tap()
        XCTAssertTrue(element(app, "compose-view").disappears(within: 5))
        app.buttons["compose-button"].tap()
        XCTAssertTrue(app.buttons["Discard Draft"].appears(within: 10), "The kept draft wasn't offered")
        try openLink("mailto:bruno@example.com")
        XCTAssertTrue(app.buttons["Discard Draft"].appears(within: 10), "The dialog went")
        app.buttons["Discard Draft"].tap()
        XCTAssertTrue(composeIsTo(app, "bruno@example.com"), "The dialog didn't take the newer link")
        app.buttons["compose-cancel"].tap()
        XCTAssertTrue(element(app, "compose-view").disappears(within: 5))
    }

    /// A link closes an attachment's preview, and a second one straight after isn't lost.
    @MainActor
    func testMailtoLinksOpenOverAnAttachmentPreview() throws {
        let app = start(gmail: "fixture")
        element(app, "inbox-row-t-receipt").tap()
        let attachment = element(app, "attachment-m-receipt-1-2")
        XCTAssertTrue(attachment.appears(within: 10), "The receipt's attachment isn't listed")
        attachment.tap()
        XCTAssertTrue(element(app, "attachment-preview").appears(within: 10), "Quick Look didn't open")
        try openLink("mailto:ada@example.com")
        try openLink("mailto:bruno@example.com")
        XCTAssertTrue(composeIsTo(app, "bruno@example.com"), "The second link was lost")
        app.buttons["compose-cancel"].tap()
        XCTAssertTrue(element(app, "compose-view").disappears(within: 5))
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

    /// Attaches the next made-up file through the Debug-only hook in the attachment bar, standing in for the system
    /// pickers, which a UI test can't drive reliably.
    @MainActor
    private func attachTestFile(_ app: XCUIApplication) {
        let hook = app.buttons["compose-attach-test-file"]
        XCTAssertTrue(hook.appears(within: 5), "No Debug attach hook in the attachment bar")
        // In the bar at the sheet's bottom, so no scroll of the message can put it out of reach.
        XCTAssertTrue(hook.isHittable, "The Debug attach hook can't be tapped")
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
                // The buttons keep the bar's margin and a gap between Cancel and Send, even at the largest size.
                let sheet = element(app, "compose-view").frame
                XCTAssertGreaterThanOrEqual(cancel.frame.minX - sheet.minX, 19, "Cancel is past the margin at \(size)")
                XCTAssertGreaterThanOrEqual(sheet.maxX - send.frame.maxX, 19, "Send is past the margin at \(size)")
                XCTAssertGreaterThanOrEqual(send.frame.minX - cancel.frame.maxX, 4, "Cancel touches Send at \(size)")
                // The sheet's content stays inside it: no row wider than the sheet pushes it past the screen's
                // edge, and the bar's top isn't moved above the screen's while the keyboard is up.
                XCTAssertGreaterThanOrEqual(sheet.minX, window.minX, "The sheet's content is past its edge at \(size)")
                XCTAssertGreaterThanOrEqual(cancel.frame.minY, window.minY, "Cancel's top is off the screen at \(size)")
                XCTAssertGreaterThanOrEqual(send.frame.minY, window.minY, "Send's top is off the screen at \(size)")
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

    @MainActor
    func testSendsWhileSignInHandoffToTheMailServiceIsUnavailable() {
        let app = SharedApp.start(auth: "signed-out", service: "unreachable", gmail: "fixture")
        let signIn = app.buttons["sign-in-button"]
        XCTAssertTrue(signIn.appears(within: 10))
        signIn.tap()

        XCTAssertTrue(element(app, "inbox-row-t-lunch").appears(within: 15))
        app.buttons["settings-button"].tap()
        let handOff = element(app, "service-hand-off")
        XCTAssertTrue(handOff.holds(NSPredicate(format: "label CONTAINS %@", "keeps trying"), within: 10))
        app.buttons["settings-close"].tap()
        XCTAssertTrue(element(app, "settings-view").disappears(within: 5))

        openCompose(app)
        type(app, "ada@example.com", into: "compose-to")
        type(app, "Lunch on Friday", into: "compose-subject")
        sendButton(app).tap()
        XCTAssertTrue(element(app, "compose-view").disappears(within: 15))
        XCTAssertTrue(sends(app, are: 1))
    }

    @MainActor
    func testAllFiveOfflineActionsSurviveTerminationAndReconnect() {
        defer { SharedApp.endLaunch() }
        let fixture = start(gmail: "fixture")
        for threadID in ["t-lunch", "t-news", "t-alias", "t-garden"] {
            XCTAssertTrue(element(fixture, "inbox-row-\(threadID)").appears(within: 15))
        }
        var app = launchWithSchedulerOutage(gmail: "offline")

        triage("t-lunch", action: "thread-archive", in: app)
        triage("t-news", action: "thread-trash", in: app)
        openThread("t-alias", in: app)
        openThreadLabels(app)
        app.buttons["Add Follow Up"].tap()
        expectFollowUpApplied(app)
        backToInbox(app)
        snoozeGarden(app)
        expectOfflineTriage(app)

        openCompose(app)
        XCTAssertTrue(fromPicker(app).holds(NSPredicate(format: "value CONTAINS %@", "sam@example.com"), within: 10))
        fill(app)
        sendButton(app).tap()

        let status = app.staticTexts["compose-status"]
        XCTAssertTrue(status.appears(within: 15), "No queued feedback")
        XCTAssertTrue(status.label.contains("Mail queued"), "Got: \(status.label)")
        screenshot(app, "compose-queued")
        app.buttons["compose-cancel"].tap()
        XCTAssertTrue(element(app, "compose-view").disappears(within: 5))
        XCTAssertTrue(sends(app, are: 0), "The fake Gmail took mail while offline")

        app.terminate()
        XCTAssertEqual(app.state, .notRunning)
        app = launchWithSchedulerOutage(gmail: "offline")
        expectOfflineTriage(app)
        openThread("t-alias", in: app)
        expectFollowUpApplied(app)
        backToInbox(app)
        XCTAssertTrue(element(app, "outgoing-mail-status").appears(within: 15))
        screenshot(app, "inbox-send-queued")
        XCTAssertTrue(sends(app, are: 0))

        app = SharedApp.launch(auth: "signed-in", gmail: "fixture", keepStore: true)
        XCTAssertTrue(sends(app, are: 1), "Reconnect didn't deliver queued mail")
        XCTAssertTrue(element(app, "outgoing-mail-status").disappears(within: 15))
        expectOfflineTriage(app)
        app.swipeDown()
        XCTAssertTrue(sends(app, are: 1), "A further refresh sent the mail again")
    }
    @MainActor
    func testCachedMailTriageAndSendDuringSchedulerOutage() {
        defer { SharedApp.endLaunch() }
        let fixture = start(gmail: "fixture")
        XCTAssertTrue(element(fixture, "inbox-row-t-lunch").appears(within: 15))
        let app = launchWithSchedulerOutage(gmail: "fixture")

        openThread("t-lunch", in: app)
        let body = element(app, "message-body-m-lunch-1")
        XCTAssertTrue(body.holds(NSPredicate(format: "label CONTAINS %@", "The new place on Elm Street"), within: 10))
        app.buttons["thread-archive"].tap()
        XCTAssertTrue(element(app, "inbox-row-t-lunch").disappears(within: 10))
        snoozeGarden(app)

        openCompose(app)
        type(app, "ada@example.com", into: "compose-to")
        type(app, "Garden plans", into: "compose-subject")
        sendButton(app).tap()
        XCTAssertTrue(element(app, "compose-view").disappears(within: 15))
        XCTAssertTrue(sends(app, are: 1))
        openSnoozedAndCheckGarden(app)
    }

    @MainActor
    private func launchWithSchedulerOutage(gmail: String) -> XCUIApplication {
        // A scenario switch replaces the auth fixture and Gmail responses but keeps the same sync engine.
        SharedApp.launch(auth: "signed-in", service: "unreachable", gmail: gmail, keepStore: true,
                         arguments: ["--pillar-fake-snooze-unreachable"])
    }

    @MainActor
    private func openThread(_ threadID: String, in app: XCUIApplication) {
        let row = element(app, "inbox-row-\(threadID)")
        XCTAssertTrue(row.appears(within: 15))
        row.tap()
        XCTAssertTrue(element(app, "thread-\(threadID)").appears(within: 10))
    }

    @MainActor
    private func triage(_ threadID: String, action: String, in app: XCUIApplication) {
        openThread(threadID, in: app)
        if action == "thread-trash" { app.buttons["thread-more-actions"].tap() }
        let button = app.buttons[action]
        XCTAssertTrue(button.appears(within: 10))
        button.tap()
        XCTAssertTrue(element(app, "thread-\(threadID)").disappears(within: 10))
        XCTAssertTrue(element(app, "inbox-row-\(threadID)").disappears(within: 10))
    }

    @MainActor
    private func openThreadLabels(_ app: XCUIApplication) {
        let more = app.buttons["thread-more-actions"]
        XCTAssertTrue(more.holds(NSPredicate(format: "enabled == true"), within: 10))
        more.tap()
        app.buttons["thread-labels"].tap()
    }

    @MainActor
    private func expectFollowUpApplied(_ app: XCUIApplication) {
        openThreadLabels(app)
        XCTAssertTrue(app.buttons["Remove Follow Up"].appears(within: 10))
        // Close the menu without altering the label. The thread header lies outside the menu.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.9)).tap()
        XCTAssertTrue(app.buttons["Remove Follow Up"].disappears(within: 5))
    }

    @MainActor
    private func snoozeGarden(_ app: XCUIApplication) {
        openThread("t-garden", in: app)
        app.buttons["thread-more-actions"].tap()
        app.buttons["thread-snooze"].tap()
        app.buttons["snooze-one-hour"].tap()
        let save = app.buttons["snooze-save"]
        save.tap()
        XCTAssertTrue(save.disappears(within: 5))
        backToInbox(app)
        XCTAssertTrue(element(app, "inbox-row-t-garden").disappears(within: 10))
    }

    @MainActor
    private func backToInbox(_ app: XCUIApplication) {
        let back = app.buttons.matching(NSPredicate(format: "identifier == 'BackButton' OR label == 'Inbox'")).firstMatch
        XCTAssertTrue(back.appears(within: 5))
        back.tap()
    }

    @MainActor
    private func openSnoozedAndCheckGarden(_ app: XCUIApplication) {
        app.buttons["inbox-snoozed"].tap()
        XCTAssertTrue(element(app, "snoozed-row-t-garden").appears(within: 10))
        backToInbox(app)
    }

    @MainActor
    private func expectOfflineTriage(_ app: XCUIApplication) {
        XCTAssertTrue(element(app, "inbox-row-t-alias").appears(within: 15))
        for threadID in ["t-lunch", "t-news", "t-garden"] {
            XCTAssertFalse(element(app, "inbox-row-\(threadID)").exists)
        }
        openSnoozedAndCheckGarden(app)
    }

    // MARK: The Focus layout (decision 0090)

    /// At the default text size, with the keyboard up, the To and subject rows take at most 88 points together, and
    /// they grow at a larger size. The larger size is its own launch, which is ended so later tests start at the
    /// default.
    @MainActor
    func testFocusToAndSubjectFitIn88PointsWithTheKeyboardUp() {
        defer { SharedApp.endLaunch() }
        let app = start(gmail: "fixture")
        openCompose(app)
        let height = toAndSubjectHeight(app)
        XCTAssertLessThanOrEqual(height, 88, "The To and subject rows take \(height) points")
        XCTAssertGreaterThan(height, 44, "The rows measured \(height) points: not two rows")
        screenshot(app, "compose-focus-default")
        // With the summary and the subject row both showing, the bound holds too.
        app.textFields["compose-subject"].tap()
        XCTAssertTrue(app.buttons["compose-to-summary"].appears(within: 5), "To didn't collapse")
        let collapsed = element(app, "compose-subject-row").frame.maxY - element(app, "compose-to-row").frame.minY
        XCTAssertLessThanOrEqual(collapsed, 88, "The summary and subject rows take \(collapsed) points")
        discardCompose(app)

        let large = launch(size: "UICTContentSizeCategoryXXL")
        openCompose(large)
        let larger = toAndSubjectHeight(large)
        XCTAssertGreaterThan(larger, height, "The rows didn't grow at Extra Extra Large: \(larger) points")
        discardCompose(large)
    }

    /// With a message longer than the screen, at the default size and at Accessibility Large, the To and subject
    /// rows scroll away with the message and the bar stays: Send and Cancel stay hittable, where they were, and the
    /// last line typed is in view above the keyboard.
    @MainActor
    func testFocusSendAndCancelStayWhileScrollingALongMessage() {
        defer { SharedApp.endLaunch() }
        let lines = (1...24).map { "Line \($0) of the plan for the spring fair." }
        for size in ["UICTContentSizeCategoryL", "UICTContentSizeCategoryAccessibilityL"] {
            let app = launch(size: size)
            openCompose(app)
            type(app, "ada@example.com", into: "compose-to")
            type(app, "Spring fair", into: "compose-subject")
            let send = app.buttons["compose-send"]
            let cancel = app.buttons["compose-cancel"]
            XCTAssertTrue(send.appears(within: 5))
            let sendFrame = send.frame, cancelFrame = cancel.frame
            let body = app.textFields["compose-body"].exists ? app.textFields["compose-body"] : app.textViews["compose-body"]
            body.tap()
            for chunk in stride(from: 0, to: lines.count, by: 6) {
                body.typeText(lines[chunk..<min(chunk + 6, lines.count)].joined(separator: "\n") + "\n")
            }
            body.typeText("The last line.")
            let keyboard = app.keyboards.firstMatch
            XCTAssertTrue(keyboard.appears(within: 5), "The keyboard went at \(size)")
            // The sheet scrolls on the turn after each keystroke: give the last one that turn. The cursor is at the
            // end, so the message's last line ends at its end marker, a Debug-only element in the fake-data mode:
            // the field's own frame is clipped to what shows, so it can't say whether its end is in view.
            let end = element(app, "compose-message-end")
            XCTAssertTrue(end.appears(within: 5), "No end marker on the message at \(size)")
            let inView = { (end.frame.height > 0 && end.frame.maxY <= self.visibleBottom(app, keyboard)
                && end.frame.minY - 20 > send.frame.maxY) }
            XCTAssertTrue(eventually(within: 2, inView),
                          "The last line isn't in view above the keyboard at \(size): end \(end.frame), keyboard "
                            + "\(keyboard.frame), bar \(send.frame)")
            screenshot(app, "compose-long-message-\(size)")

            XCTAssertTrue(send.isHittable, "Send can't be tapped with a long message at \(size)")
            XCTAssertTrue(cancel.isHittable, "Cancel can't be tapped with a long message at \(size)")
            XCTAssertEqual(send.frame, sendFrame, "Send moved at \(size)")
            XCTAssertEqual(cancel.frame, cancelFrame, "Cancel moved at \(size)")
            // The rows scrolled away under the bar with the message.
            let to = element(app, "compose-to-row")
            XCTAssertTrue(!to.exists || to.frame.maxY <= send.frame.maxY, "The To row didn't scroll away at \(size)")
            discardCompose(app)
        }
    }

    /// A reply written above its quote, past the room above the keyboard: the line being typed stays in view above
    /// the keyboard, though the cursor is never at the message's end, and Send and Cancel stay hittable.
    @MainActor
    func testFocusAReplyWrittenAboveItsQuoteKeepsTheTypedLineAboveTheKeyboard() {
        defer { SharedApp.endLaunch() }
        let app = launch(size: "UICTContentSizeCategoryL")
        element(app, "inbox-row-t-alias").tap()
        let reply = app.buttons["message-reply-m-alias-1"]
        XCTAssertTrue(reply.appears(within: 10), "No Reply button")
        reply.tap()
        XCTAssertTrue(element(app, "compose-view").appears(within: 10), "The compose sheet didn't open")
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.appears(within: 5), "The reply's message isn't ready to type in")
        let send = app.buttons["compose-send"]
        let cancel = app.buttons["compose-cancel"]
        let lines = (1...18).map { "Reply line \($0)" }
        for chunk in stride(from: 0, to: lines.count, by: 6) {
            app.typeText(lines[chunk..<min(chunk + 6, lines.count)].joined(separator: "\n") + "\n")
        }
        app.typeText("The last typed line.")
        let body = app.textFields["compose-body"].exists ? app.textFields["compose-body"] : app.textViews["compose-body"]
        let value = body.value as? String ?? ""
        XCTAssertTrue(value.hasPrefix(lines.joined(separator: "\n") + "\nThe last typed line.\n\nOn "),
                      "The reply wasn't written above its quote: \(value.prefix(40))")
        // The line with the cursor ends at its marker, a Debug-only element in the fake-data mode.
        let caret = element(app, "compose-message-caret")
        XCTAssertTrue(caret.appears(within: 5), "No marker under the line with the cursor")
        let inView = { (caret.frame.height > 0 && caret.frame.maxY <= self.visibleBottom(app, keyboard)
            && caret.frame.minY - 20 > send.frame.maxY) }
        XCTAssertTrue(eventually(within: 2, inView),
                      "The typed line isn't in view above the keyboard: line \(caret.frame), keyboard "
                        + "\(keyboard.frame), bar \(send.frame)")
        screenshot(app, "compose-long-reply")
        XCTAssertTrue(send.isHittable, "Send can't be tapped with a long reply")
        XCTAssertTrue(cancel.isHittable, "Cancel can't be tapped with a long reply")
        discardCompose(app)
    }

    /// The same reply, with the cursor above its quote and the keyboard up: swiping down scrolls the sheet back to the
    /// To row. The sheet follows the typed line only when that line moves, never against a scroll the reader makes.
    @MainActor
    func testFocusAReplyWrittenAboveItsQuoteScrollsBackToTheToRow() {
        defer { SharedApp.endLaunch() }
        let app = launch(size: "UICTContentSizeCategoryL")
        element(app, "inbox-row-t-alias").tap()
        let reply = app.buttons["message-reply-m-alias-1"]
        XCTAssertTrue(reply.appears(within: 10), "No Reply button")
        reply.tap()
        XCTAssertTrue(app.keyboards.firstMatch.appears(within: 10), "The reply's message isn't ready to type in")
        for chunk in 0..<3 { app.typeText((1...6).map { "Reply line \(chunk * 6 + $0)\n" }.joined()) }
        let to = element(app, "compose-to-row"), send = app.buttons["compose-send"]
        let toShows = { to.exists && to.frame.minY >= send.frame.maxY }
        XCTAssertTrue(eventually(within: 2) { !toShows() }, "The To row didn't scroll away: \(to.frame)")
        for _ in 0..<3 where !toShows() { element(app, "compose-view").swipeDown(velocity: .slow) }
        XCTAssertTrue(eventually(within: 2, toShows), "Swiping down didn't bring the To row back: \(to.frame)")
        XCTAssertTrue(app.keyboards.firstMatch.exists, "The keyboard went away")
        discardCompose(app)
    }

    // MARK: The To summary (PILLAR-203)

    /// A kept draft to three recipients opens with To as a summary, which VoiceOver reads as "To", every address and a
    /// button. A tap expands it to every address in full, with the cursor there, and it collapses once the cursor
    /// leaves the recipient fields.
    @MainActor
    func testToIsASummaryOfAKeptDraftsRecipientsAndExpandsOnATap() {
        let app = start(gmail: "fixture")
        openCompose(app)
        let all = "ada@example.com, bruno@example.com, cleo@example.com"
        type(app, all, into: "compose-to")
        app.buttons["compose-cancel"].tap()
        app.buttons["Keep Draft"].tap()
        XCTAssertTrue(element(app, "compose-view").disappears(within: 5))

        app.buttons["compose-button"].tap()
        let carryOn = app.buttons["Continue Draft"]
        XCTAssertTrue(carryOn.appears(within: 5), "The kept draft wasn't offered")
        carryOn.tap()
        let summary = app.buttons["compose-to-summary"]
        XCTAssertTrue(summary.appears(within: 10), "To isn't a summary")
        XCTAssertEqual(summary.label, "To")
        XCTAssertEqual(summary.value as? String, "ada@example.com, bruno@example.com, cleo@example.com")
        XCTAssertEqual(summary.elementType, .button)
        XCTAssertFalse(element(app, "compose-to").exists, "To's field showed beside its summary")
        screenshot(app, "to-collapsed")

        summary.tap()
        let to = app.textFields["compose-to"].exists ? app.textFields["compose-to"] : app.textViews["compose-to"]
        XCTAssertTrue(to.appears(within: 5), "A tap on the summary didn't expand To")
        // Every address is a chip, on screen in full: the chips wrap onto another line rather than scrolling, and
        // none reaches past the sheet's edge (PILLAR-208).
        XCTAssertEqual(chips(app, "to"), ["ada@example.com", "bruno@example.com", "cleo@example.com"])
        let shown = chipElements(app, "to")
        XCTAssertGreaterThan(shown[2].frame.minY, shown[0].frame.maxY, "The chips stayed on one line")
        XCTAssertTrue(shown.allSatisfy { $0.frame.maxX <= app.windows.firstMatch.frame.maxX },
                      "A chip runs past the sheet's edge")
        XCTAssertTrue(app.keyboards.firstMatch.appears(within: 5), "The cursor isn't in To")
        XCTAssertFalse(summary.exists)
        screenshot(app, "to-expanded")

        app.textFields["compose-subject"].tap()
        XCTAssertTrue(summary.appears(within: 5), "To didn't collapse once the cursor left it")
        discardCompose(app)
    }

    /// A summary never hides an entry that isn't an address: its field stays expanded, with its error line, however
    /// the cursor moves.
    @MainActor
    func testToStaysExpandedWhileItHoldsAnEntryThatIsNotAnAddress() {
        let app = start(gmail: "fixture")
        openCompose(app)
        type(app, "ada@example.com, oops", into: "compose-to")
        type(app, "Spring fair", into: "compose-subject")
        XCTAssertTrue(element(app, "compose-to").exists, "To collapsed over an entry that isn't an address")
        XCTAssertTrue(element(app, "compose-invalid-to").exists, "No error line")
        XCTAssertFalse(app.buttons["compose-to-summary"].exists)
        discardCompose(app)
    }

    /// Cc and Bcc show on a tap of the Cc/Bcc control, and hide again once both are empty and the cursor leaves them.
    /// Filled and closed, the control says which hold addresses and how many, and VoiceOver reads the same.
    @MainActor
    func testCcBccOpensClosesAndReadsWhatItHolds() {
        let app = start(gmail: "fixture")
        openCompose(app)
        let control = copyFieldsControl(app)
        XCTAssertEqual(control.label, "Cc/Bcc")
        XCTAssertFalse(app.textFields["compose-cc"].exists, "A new mail opened with Cc showing")
        XCTAssertFalse(app.textFields["compose-bcc"].exists, "A new mail opened with Bcc showing")

        // Opened and left empty, they hide once the cursor goes elsewhere.
        control.tap()
        XCTAssertTrue(app.textFields["compose-cc"].appears(within: 5), "The tap didn't show Cc")
        XCTAssertTrue(app.textFields["compose-bcc"].exists, "The tap didn't show Bcc")
        app.textFields["compose-subject"].tap()
        XCTAssertTrue(app.textFields["compose-cc"].disappears(within: 5), "Empty Cc stayed with the cursor elsewhere")
        XCTAssertFalse(app.textFields["compose-bcc"].exists, "Empty Bcc stayed with the cursor elsewhere")

        // Filled, then closed with the control.
        control.tap()
        type(app, "cleo@example.com, dev@example.com", into: "compose-cc")
        screenshot(app, "compose-cc-open")
        control.tap()
        XCTAssertTrue(app.textFields["compose-cc"].disappears(within: 5), "The control didn't close Cc")
        XCTAssertFalse(app.textFields["compose-bcc"].exists, "The control didn't close Bcc")
        XCTAssertTrue(control.holds(NSPredicate(format: "label == %@", "Cc 2"), within: 5), "Got: \(control.label)")
        screenshot(app, "compose-cc-closed")
        discardCompose(app)
    }

    /// A Bcc with an entry that isn't an address stays shown, with its line, when the Cc/Bcc control closes the rows.
    @MainActor
    func testAnInvalidBccStaysShownWhenCcAndBccClose() {
        let app = start(gmail: "fixture")
        openCompose(app)
        let control = copyFieldsControl(app)
        control.tap()
        type(app, "dev@", into: "compose-bcc")
        app.textFields["compose-subject"].tap()
        control.tap()
        XCTAssertTrue(app.textFields["compose-cc"].disappears(within: 5), "The control didn't close Cc")
        XCTAssertTrue(app.textFields["compose-bcc"].exists, "The Bcc with an entry that isn't an address was hidden")
        let invalid = app.staticTexts["compose-invalid-bcc"]
        XCTAssertTrue(invalid.appears(within: 5), "No \"Not an address\" line for Bcc")
        XCTAssertTrue(invalid.label.contains("dev@"), "Got: \(invalid.label)")
        screenshot(app, "compose-invalid-bcc")
        discardCompose(app)
    }

    /// The Cc/Bcc control closes the rows while the cursor is in a Bcc with an entry that isn't an address: the
    /// cursor stays, and the row stays with it as the entry is corrected, until the cursor leaves.
    @MainActor
    func testABccWithTheCursorStaysWhenTheControlClosesTheRows() {
        let app = start(gmail: "fixture")
        openCompose(app)
        let control = copyFieldsControl(app)
        control.tap()
        type(app, "dev@", into: "compose-bcc")
        control.tap()
        let bcc = app.textFields["compose-bcc"]
        XCTAssertTrue(app.textFields["compose-cc"].disappears(within: 5), "The control didn't close Cc")
        XCTAssertTrue(bcc.exists, "The Bcc with the cursor was hidden")
        XCTAssertTrue(hasKeyboardFocus(bcc), "The control moved the cursor out of the invalid Bcc")
        bcc.typeText("example.com")
        XCTAssertTrue(bcc.exists, "Correcting the entry hid the Bcc with the cursor in it")
        XCTAssertTrue(hasKeyboardFocus(bcc), "Correcting the entry took the cursor out of Bcc")
        XCTAssertEqual(bcc.value as? String, "dev@example.com")
        app.textFields["compose-subject"].tap()
        XCTAssertTrue(bcc.disappears(within: 5), "The valid Bcc stayed with the rows closed and the cursor elsewhere")
        XCTAssertTrue(control.holds(NSPredicate(format: "label == %@", "Bcc 1"), within: 5), "Got: \(control.label)")
        discardCompose(app)
    }

    // MARK: The attachment bar (PILLAR-210)

    /// The attachment bar's Photos, Files and keyboard-dismiss controls.
    @MainActor
    private func barControls(_ app: XCUIApplication) -> (photos: XCUIElement, files: XCUIElement, dismiss: XCUIElement) {
        (app.buttons["compose-photos"], app.buttons["compose-files"], app.buttons["compose-dismiss-keyboard"])
    }

    /// While the message has the cursor, the bar sits directly above the keyboard with Photos and Files at its leading
    /// side, each with its word, and the keyboard-dismiss button at its trailing side, which puts the keyboard away.
    /// With the keyboard down, Photos and Files stay in the same bar at the sheet's bottom, without the dismiss button.
    /// The top bar is Cancel, the sending address and Send, with no Attach menu.
    @MainActor
    func testTheAttachmentBarSitsAboveTheKeyboardWhileTheMessageIsWritten() {
        let app = start(gmail: "fixture")
        openCompose(app)
        XCTAssertFalse(app.buttons["compose-attach"].exists, "The Attach menu is still in the top bar")
        XCTAssertTrue(app.buttons["compose-cancel"].exists && sendButton(app).exists && fromPicker(app).exists)
        type(app, "ada@example.com", into: "compose-to")
        type(app, "Spring fair", into: "compose-subject")
        type(app, "The plan.", into: "compose-body")
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.appears(within: 5), "The keyboard isn't up in the message")
        let (photos, files, dismiss) = barControls(app)
        XCTAssertTrue(photos.appears(within: 5), "No Photos above the keyboard")
        for (control, name) in [(photos, "Photos"), (files, "Files"), (dismiss, "the dismiss button")] {
            XCTAssertTrue(control.exists && control.isHittable, "\(name) can't be tapped with the keyboard up")
        }
        XCTAssertEqual(photos.label, "Photos")
        XCTAssertEqual(files.label, "Files")
        XCTAssertLessThan(photos.frame.maxX, files.frame.minX, "Files isn't after Photos")
        XCTAssertGreaterThan(dismiss.frame.minX, files.frame.maxX, "The dismiss button isn't at the trailing side")
        // Directly above the keyboard: its suggestion bar, where it has one, counts as the keyboard.
        let top = visibleBottom(app, keyboard)
        // The bar's frame here is its controls', so the gap is only its 10 pt padding under them.
        let bar = element(app, "compose-attachment-bar").frame
        XCTAssertEqual(top - bar.maxY, 10, accuracy: 2, "The bar isn't directly above the keyboard: bar \(bar), top \(top)")
        // The message's end, where the cursor is, shows above the bar, not under it.
        let end = element(app, "compose-message-end")
        XCTAssertTrue(eventually(within: 2) { end.exists && end.frame.maxY <= photos.frame.minY + 1 },
                      "The message's end is under the bar: end \(end.frame), Photos \(photos.frame)")
        screenshot(app, "compose-attachment-bar-keyboard")

        dismiss.tap()
        XCTAssertTrue(keyboard.disappears(within: 5), "The dismiss button didn't put the keyboard away")
        XCTAssertTrue(dismiss.disappears(within: 5), "The dismiss button stayed with the keyboard down")
        XCTAssertTrue(photos.isHittable && files.isHittable, "Photos and Files went with the keyboard")
        let sheet = element(app, "compose-view").frame
        XCTAssertGreaterThan(photos.frame.minY, sheet.maxY - 100, "The bar isn't at the sheet's bottom")
        screenshot(app, "compose-attachment-bar-down")
        discardCompose(app)
    }

    /// While a recipient field or the subject has the cursor, the bar isn't shown above the keyboard.
    @MainActor
    func testTheAttachmentBarIsHiddenWhileARecipientOrTheSubjectIsWritten() {
        let app = start(gmail: "fixture")
        openCompose(app)
        let (photos, files, dismiss) = barControls(app)
        // Each recipient ends in a separator, so no suggestion list (PILLAR-205) covers the rows under it.
        for (field, text) in [("compose-to", "ada@example.com, "), ("compose-subject", "a")] {
            type(app, text, into: field)
            XCTAssertTrue(app.keyboards.firstMatch.appears(within: 5), "The keyboard isn't up in \(field)")
            XCTAssertTrue(photos.disappears(within: 5), "The bar shows above the keyboard in \(field)")
            XCTAssertFalse(files.exists || dismiss.exists, "The bar shows above the keyboard in \(field)")
        }
        copyFieldsControl(app).tap()
        type(app, "sam@example.com, ", into: "compose-cc")
        XCTAssertFalse(photos.exists, "The bar shows above the keyboard in Cc")
        // Back in the message, it is there again.
        type(app, "b", into: "compose-body")
        XCTAssertTrue(photos.appears(within: 5) && dismiss.exists, "The bar didn't come back in the message")
        discardCompose(app)
    }

    /// Two test files attached under a message longer than the screen scroll their previews into view above the bar,
    /// and the top bar stays. Each preview reads its name and size to VoiceOver, and its remove button its name.
    @MainActor
    func testAttachingUnderALongMessageScrollsThePreviewsIntoView() {
        let app = start(gmail: "fixture")
        openCompose(app)
        type(app, "ada@example.com", into: "compose-to")
        let lines = (1...24).map { "Line \($0) of the plan for the spring fair." }
        type(app, lines.joined(separator: "\n"), into: "compose-body")
        // While it is written, the long message's last line shows above the bar over the keyboard.
        let (photos, _, _) = barControls(app)
        let end = element(app, "compose-message-end")
        XCTAssertTrue(eventually(within: 2) { end.exists && photos.exists && end.frame.maxY <= photos.frame.minY + 1 },
                      "The message's last line is under the bar: end \(end.frame), Photos \(photos.frame)")
        attachTestFile(app)
        attachTestFile(app)
        let notes = element(app, "compose-attachment-0")
        let plan = element(app, "compose-attachment-1")
        XCTAssertTrue(plan.appears(within: 5), "The second attachment has no preview")
        XCTAssertTrue(eventually(within: 3) { notes.isHittable && plan.isHittable },
                      "The previews aren't in view: \(notes.frame), \(plan.frame)")
        XCTAssertLessThanOrEqual(plan.frame.maxY, photos.frame.minY + 1, "The last preview is under the bar")
        XCTAssertTrue(app.buttons["compose-cancel"].isHittable && sendButton(app).isHittable, "The top bar went")
        XCTAssertTrue(notes.label.hasPrefix("Café notes.txt, "), "Got: \(notes.label)")
        XCTAssertTrue(plan.label.hasPrefix("Hall plan.png, "), "Got: \(plan.label)")
        XCTAssertTrue(plan.label.contains("KB") || plan.label.contains("bytes"), "No size: \(plan.label)")
        XCTAssertEqual(app.buttons["compose-remove-attachment-1"].label, "Remove Hall plan.png")
        screenshot(app, "compose-previews-long-message")
        discardCompose(app)
    }

    /// Whether `field` has the keyboard's cursor.
    @MainActor
    private func hasKeyboardFocus(_ field: XCUIElement) -> Bool {
        (field.value(forKey: "hasKeyboardFocus") as? Bool) ?? false
    }

    // MARK: Accessibility (PILLAR-211)

    /// The kinds of element VoiceOver reads as a control.
    private static let controls: Set<XCUIElement.ElementType> = [
        .button, .textField, .textView, .switch, .link, .menuButton,
    ]

    /// The app's elements as VoiceOver reaches them: a depth-first walk of one snapshot, leaving out the keyboard,
    /// which is the system's. Each comes with whether it is inside a control with a label, as a menu's own button is
    /// inside the From control: VoiceOver reads that control as one element, by its label.
    @MainActor
    private func walk(_ app: XCUIApplication) throws -> [(element: XCUIElementSnapshot, inLabelled: Bool)] {
        var found: [(XCUIElementSnapshot, Bool)] = []
        func visit(_ element: XCUIElementSnapshot, inLabelled: Bool) {
            guard element.elementType != .keyboard else { return }
            found.append((element, inLabelled))
            let labelled = inLabelled || (Self.controls.contains(element.elementType) && !element.label.isEmpty)
            for child in element.children { visit(child, inLabelled: labelled) }
        }
        visit(try app.snapshot(), inLabelled: false)
        return found
    }

    /// What each of the sheet's controls is in the order the goal's check 5 names, by its identifier: nil for an
    /// element the order doesn't name. The Debug-only attach hook is left out: it exists only in a Debug build's
    /// fake-data mode, for the UI tests.
    private static func orderName(_ id: String) -> String? {
        let fixed = [
            "compose-cancel": "Cancel", "compose-from": "From", "compose-send": "Send", "compose-to": "To",
            "compose-to-summary": "To", "compose-copy-fields": "Cc/Bcc", "compose-cc": "Cc", "compose-bcc": "Bcc",
            "compose-subject": "Subject", "compose-body": "Message", "compose-photos": "Photos",
            "compose-files": "Files", "compose-dismiss-keyboard": "Hide Keyboard",
            // PILLAR-209's message for an address the mail already has, in the row of the field it was typed in.
            "compose-notice-to": "To notice", "compose-notice-cc": "Cc notice", "compose-notice-bcc": "Bcc notice",
        ]
        if let name = fixed[id] { return name }
        for (prefix, name) in [
            ("compose-to-chip-", "To chip"), ("compose-cc-chip-", "Cc chip"), ("compose-bcc-chip-", "Bcc chip"),
            ("compose-suggestion-", "Suggestion"), ("compose-attachment-", "Attachment"),
            ("compose-remove-attachment-", "Attachment"),
        ] where id.hasPrefix(prefix) && id.dropFirst(prefix.count).allSatisfy(\.isNumber) {
            // A numbered element only: "compose-attachment-bar" is the bar, not a preview.
            return name
        }
        return nil
    }

    /// Checks that the sheet's controls come in `expected` order, each named by `orderName(_:)`, with repeats in a
    /// row counted once (an attachment's preview and its remove button; one chip after another), and that every
    /// button, text field and text view in the app outside the keyboard has a label VoiceOver can read, or is inside
    /// a control that has.
    @MainActor
    private func assertOrderAndLabels(_ app: XCUIApplication, _ expected: [String], _ state: String,
                                      file: StaticString = #filePath, line: UInt = #line) throws {
        let elements = try walk(app)
        var order: [String] = []
        for name in elements.compactMap({ Self.orderName($0.element.identifier) }) where order.last != name {
            order.append(name)
        }
        XCTAssertEqual(order, expected, "The order in \(state)", file: file, line: line)
        let unlabelled = elements.filter { !$0.inLabelled }.map(\.element).filter {
            Self.controls.contains($0.elementType) && !$0.frame.isEmpty
                && $0.label.trimmingCharacters(in: .whitespaces).isEmpty
        }
        if !unlabelled.isEmpty {
            let tree = XCTAttachment(string: app.debugDescription)
            tree.name = "unlabelled-\(state)"
            tree.lifetime = .keepAlways
            add(tree)
        }
        XCTAssertTrue(unlabelled.isEmpty,
                      "Controls with no label in \(state): \(unlabelled.map { "\($0.elementType.rawValue) '\($0.identifier)' \($0.frame)" })",
                      file: file, line: line)
    }

    /// The accessibility audit's issues this sheet doesn't fix, each with its reason; any other fails the test.
    /// Each is matched by its audit type and the identifier of the element it names, or the label of one without.
    private static let auditExceptions: [(type: XCUIAccessibilityAuditType, element: String, reason: String)] = [
        (.contrast, "compose-send",
         "Send is dimmed while the mail can't be sent, as the system dims a disabled button; enabled, it passes"),
        (.dynamicType, "compose-cancel",
         "The bar keeps Cancel on one line and lets it shrink a little at the largest sizes (PILLAR-213), which "
             + "testFR24SendAndCancelStayWhileTypingAtLargeTextSizes checks"),
        (.dynamicType, "compose-send", "As Cancel: Send keeps to one line in the bar at every size (PILLAR-213)"),
        (.dynamicType, "sam@example.com",
         "The sending address keeps to one line, truncated in the middle, and moves to a line of its own when that "
             + "can't show enough of it (PILLAR-213)"),
        (.textClipped, "sam@example.com", "As above: the address truncates in the middle by design (PILLAR-213)"),
        (.contrast, "compose-invalid-to",
         "\"Not an address: may\" shows once the audit takes the cursor out of To, so it isn't in the state audited. "
             + "Theme.error on the background is 5.2:1 in light and 5.5:1 in dark, past WCAG AA's 4.5:1; the audit "
             + "samples the footnote's thin, anti-aliased strokes"),
    ]

    /// As `auditExceptions`, for issues seen only in some states: each also matches the issue's description, and only
    /// in the states it names.
    private static let stateAuditExceptions: [(type: XCUIAccessibilityAuditType, element: String, description: String,
                                               states: Set<String>, reason: String)] = [
        (.elementDetection, "", "Potentially inaccessible text", ["find-a-recipient-light", "find-a-recipient-dark"],
         "The recipient rows' names (To, Cc, Bcc) are hidden from VoiceOver, which reads each as its field's label"),
        (.contrast, "may", "Contrast failed", ["find-a-recipient-light", "find-a-recipient-dark"],
         "The typed \"may\" is Theme.textPrimary on Theme.background, 15.8:1 in light and 16.5:1 in dark. The audit "
             + "can sample the blinking caret over its \"y\", the accent at 3.0:1 against the text in light and 1.9:1 "
             + "in dark, as a failed attempt showed"),
        (.contrast, "Photos", "Contrast failed", ["find-a-recipient-light", "find-a-recipient-dark"],
         "The attachment bar isn't in this state: it shows only once the keyboard is down, and slides in at the "
             + "sheet's bottom when the audit takes the cursor out of To, so the audit can sample it part way. "
             + "Settled, its accent on Theme.background is 5.3:1 in light, and the Write states' audits pass it"),
        (.contrast, "Files", "Contrast failed", ["find-a-recipient-light", "find-a-recipient-dark"],
         "As Photos, beside it in the attachment bar"),
    ]

    /// The issues excepted only when the audit names no element at all (`issue.element` is nil), in the Write states.
    private static let writeIssuesWithNoElement: [(type: XCUIAccessibilityAuditType, description: String,
                                                   reason: String)] = [
        (.elementDetection, "Potentially inaccessible text",
         "Intermittent, in about half the runs, light and dark together. Not caused by the To summary's chevron: it "
             + "came alike in 7 runs on three layouts of it. PILLAR-301 will find the text and fix it"),
    ]

    /// The subject's "Text clipped", only on CI's iPhone Duo: the audit names it only with the keyboard down, so
    /// `checkFocusStates` audits the Write state again that way and excepts there only this, by name. With the
    /// keyboard up the same issue comes with no element, and is excepted only as often as the keyboard-down audit
    /// names the subject.
    private static let subjectClipped: (type: XCUIAccessibilityAuditType, element: String, reason: String) = (
        .textClipped, "compose-subject",
        "The subject is a one-line field and doesn't wrap, so on the narrow iPhone Duo, at the largest text "
            + "sizes, a subject longer than the row shows only in part. At the default size \"Weekend plans\" shows "
            + "whole. Sweep task PILLAR-212 has letting it wrap")

    /// Runs the accessibility audit on the app as it is, in `state`, attaches what it found, and returns each issue
    /// `auditExceptions` doesn't list.
    /// `clippedWithNoElement` is how many "Text clipped" issues with no element it may except, and `subjectClipped` is
    /// excepted only where `namesSubject` says. Also returns how many of each it found.
    @MainActor
    private func audit(_ app: XCUIApplication, _ state: String, clippedWithNoElement: Int = 0,
                       namesSubject: Bool = false) throws -> (failures: [String], clippedWithNoElement: Int,
                                                              subjectClipped: Int) {
        var found: [String] = []
        var failed: [String] = []
        var clipped = 0
        var subject = 0
        // Every issue is taken here and judged below, so the test lists all of them, not only the first.
        try app.performAccessibilityAudit { issue in
            let name = issue.element.map { $0.identifier.isEmpty ? $0.label : $0.identifier } ?? ""
            let unnamedClip = issue.element == nil && issue.auditType == .textClipped
            let subjectClip = namesSubject && Self.subjectClipped.type == issue.auditType
                && Self.subjectClipped.element == name
            if unnamedClip { clipped += 1 }
            if subjectClip { subject += 1 }
            let excepted = (unnamedClip && clipped <= clippedWithNoElement) || subjectClip
                || Self.auditExceptions.contains { $0.type == issue.auditType && $0.element == name }
                || Self.stateAuditExceptions.contains {
                    $0.type == issue.auditType && $0.element == name && $0.description == issue.compactDescription
                        && $0.states.contains(state)
                }
                || (issue.element == nil && state.hasPrefix("write-") && Self.writeIssuesWithNoElement.contains {
                    $0.type == issue.auditType && $0.description == issue.compactDescription
                })
            let line = "\(issue.auditType.rawValue) '\(name)': \(issue.compactDescription)"
            found.append((excepted ? "excepted " : "FAILED ") + line)
            if !excepted { failed.append(line) }
            return true
        }
        let report = XCTAttachment(string: found.joined(separator: "\n"))
        report.name = "audit-\(state)"
        report.lifetime = .keepAlways
        add(report)
        return (failed.map { "\(state): \($0)" }, clipped, subject)
    }

    /// The goal's check 5 (PILLAR-211): every control in the sheet has a label, and VoiceOver reaches them in the
    /// order Cancel, sender, Send, To (its chips, then its entry), the Cc/Bcc control, Cc and Bcc when shown, Subject,
    /// Message, the attachment previews, Photos, Files and the keyboard dismiss. The accessibility audit passes, but
    /// for the issues `auditExceptions` lists with their reasons, on the mockup's two states, "Find a recipient"
    /// ("may" in To, both Maya Chens and May Patel listed) and "Write" (a Maya Chen summary, "Weekend plans", a short
    /// message, the attachment bar above the keyboard), in light and dark. Each is attached as a capture.
    ///
    /// Dark is a launch of its own with `--pillar-dark-appearance` (the app's `AppEnvironment`), which draws the app
    /// dark: `XCUIDevice.appearance` left the app drawing light on this simulator. So both states are made once in
    /// each appearance, and the later checks of every row run in light only.
    @MainActor
    func testFocusAccessibilityLabelsAndOrder() throws {
        defer { SharedApp.endLaunch() }
        // Judged at the end, so one run lists every state's issues.
        var auditFailures: [String] = []
        for dark in [false, true] {
            auditFailures += try checkFocusStates(dark: dark)
        }
        XCTAssertTrue(auditFailures.isEmpty, "The accessibility audit found: \(auditFailures)")
    }

    /// One launch of `testFocusAccessibilityLabelsAndOrder`, in light or dark: makes both states, checks their order
    /// and labels, captures and audits each, and in light goes on to every row. Returns the audit's unexcepted issues.
    @MainActor
    private func checkFocusStates(dark: Bool) throws -> [String] {
        let appearance = dark ? "dark" : "light"
        var auditFailures: [String] = []
        SharedApp.endLaunch()
        let app = SharedApp.launch(auth: "signed-in", gmail: "recipients",
                                   arguments: dark ? ["--pillar-dark-appearance"] : [])
        XCTAssertTrue(element(app, "inbox-row-t-lunch").appears(within: 15), "The recipients mail didn't sync")
        XCTAssertTrue(element(app, "splash-view").disappears(within: 10), "The splash stayed")
        openCompose(app)
        XCTAssertTrue(fromPicker(app).holds(NSPredicate(format: "value CONTAINS %@", "sam@example.com"), within: 10),
                      "The From picker never showed the default address")

        // 01 Find a recipient.
        let to = field(app, "compose-to")
        XCTAssertTrue(app.keyboards.firstMatch.appears(within: 5) && hasKeyboardFocus(to), "The sheet didn't open in To")
        // A fresh simulator's keyboard first shows its slide-to-type tip over itself, which would be in the capture
        // and the audit.
        let tip = app.keyboards.buttons["Continue"]
        if tip.waitForExistence(timeout: 2) {
            tip.tap()
            XCTAssertTrue(tip.disappears(within: 5), "The slide-to-type tip stayed")
        }
        to.typeText("may")
        let rows = (0..<3).map { app.buttons["compose-suggestion-\($0)"] }
        XCTAssertTrue(rows[2].appears(within: 10), "Three suggestions didn't show for \"may\"")
        XCTAssertEqual(rows.map(\.label), ["Maya Chen, maya@example.com", "Maya Chen, mchen@studio.example.com",
                                           "May Patel, may@example.com"])
        try assertOrderAndLabels(app, ["Cancel", "From", "Send", "To", "Cc/Bcc", "Suggestion"],
                                 "Find a recipient, \(appearance)")
        // The capture before the audit, which can take the cursor out of To and so end the suggestions.
        screenshot(app, "focus-find-a-recipient-\(appearance)")
        auditFailures += try audit(app, "find-a-recipient-\(appearance)").failures

        // 02 Write, in a new mail: the audit can take the cursor out of To, which ends the suggestions. To holds the
        // first Maya Chen, whose name the local lookup finds for the summary.
        discardCompose(app)
        openCompose(app)
        type(app, "maya@example.com, ", into: "compose-to")
        type(app, "Weekend plans", into: "compose-subject")
        type(app, "Hi Maya,\n\nDoes Saturday morning still work for you? We could get coffee and walk to the "
             + "market.\n\nKyle", into: "compose-body")
        let summary = app.buttons["compose-to-summary"]
        XCTAssertTrue(summary.appears(within: 5), "To didn't collapse once the cursor left it")
        XCTAssertEqual(summary.label, "To")
        XCTAssertEqual(summary.value as? String, "maya@example.com")
        XCTAssertTrue(app.buttons["compose-dismiss-keyboard"].appears(within: 5), "No bar above the keyboard")
        try assertOrderAndLabels(
            app, ["Cancel", "From", "Send", "To", "Cc/Bcc", "Subject", "Message", "Photos", "Files", "Hide Keyboard"],
            "Write, \(appearance)")
        screenshot(app, "focus-write-\(appearance)")
        // With the keyboard down first, where the audit names what it finds clipped; then as the mockup draws it.
        app.buttons["compose-dismiss-keyboard"].tap()
        XCTAssertTrue(app.keyboards.firstMatch.disappears(within: 5), "The keyboard stayed")
        let down = try audit(app, "write-keyboard-down-\(appearance)", namesSubject: true)
        auditFailures += down.failures
        field(app, "compose-body").tap()
        XCTAssertTrue(app.buttons["compose-dismiss-keyboard"].appears(within: 5), "No bar above the keyboard")
        // PILLAR-348 quarantine: on CI's iPhone Duo this audit sometimes names the subject's "Text clipped" itself, in
        // write-light or write-dark, so it excepts `subjectClipped` by name too. Remove `namesSubject: true` here once
        // PILLAR-348 fixes the cause.
        auditFailures += try audit(app, "write-\(appearance)", clippedWithNoElement: down.subjectClipped,
                                   namesSubject: true).failures
        guard !dark else {
            discardCompose(app)
            return auditFailures
        }

        // Every row at once: Cc and Bcc shown, an attachment, and To expanded into its chips and entry.
        copyFieldsControl(app).tap()
        type(app, "cleo@example.com", into: "compose-cc")
        // PILLAR-209's message, read in the row it speaks for, after the field: an address Cc has, typed in Bcc.
        type(app, "cleo@example.com,", into: "compose-bcc")
        XCTAssertEqual(element(app, "compose-notice-bcc").label, "cleo@example.com is already in Cc")
        // To stays as it was when the cursor went to Cc: its summary, or its chip and entry.
        let toRow = summary.exists ? ["To"] : ["To chip", "To"]
        try assertOrderAndLabels(
            app,
            ["Cancel", "From", "Send"] + toRow
                + ["Cc/Bcc", "Cc chip", "Cc", "Bcc", "Bcc notice", "Subject", "Message"],
            "an address the mail already has")
        // The attachment bar shows over the keyboard while the message has the cursor.
        field(app, "compose-body").tap()
        attachTestFile(app)
        XCTAssertTrue(element(app, "compose-attachment-0").appears(within: 5), "The attachment has no preview")
        if summary.exists { summary.tap() } else { to.tap() }
        XCTAssertTrue(element(app, "compose-to-chip-0").appears(within: 5), "To didn't expand")
        XCTAssertTrue(eventually(within: 5) { self.hasKeyboardFocus(to) }, "To expanded without the cursor")
        try assertOrderAndLabels(
            app,
            // The notice stays until the next change to a recipient field.
            ["Cancel", "From", "Send", "To chip", "To", "Cc/Bcc", "Cc chip", "Cc", "Bcc", "Bcc notice", "Subject",
             "Message", "Attachment"],
            "every row, To expanded")
        type(app, " Kyle", into: "compose-body")
        XCTAssertTrue(app.buttons["compose-dismiss-keyboard"].appears(within: 5), "No bar above the keyboard")
        try assertOrderAndLabels(
            app,
            ["Cancel", "From", "Send", "To", "Cc/Bcc", "Cc chip", "Cc", "Bcc", "Bcc notice", "Subject", "Message",
             "Attachment", "Photos", "Files", "Hide Keyboard"],
            "every row, writing")
        discardCompose(app)
        return auditFailures
    }
}
