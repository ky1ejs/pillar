import XCTest

/// Reply and Forward from a thread, on the fake Google client and the fake Gmail, through the live send service.
/// Identifiers are kept in step with `ThreadView.ID`, `ComposeView.ID` and `FakeGmailSentLabel`, whose value is
/// `<thread> <raw in base64>` for the fake Gmail's last send, which these tests parse.
final class ReplyTests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    /// As `ComposeTests`: a failed test can leave the sheet up, so the next one starts from a fresh launch.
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

    /// The fixture inbox, signed in, with the send-as list stored: the From picker shows the default address.
    @MainActor
    private func start() -> XCUIApplication {
        let app = SharedApp.start(auth: "signed-in", gmail: "fixture")
        XCTAssertTrue(element(app, "inbox-row-t-alias").appears(within: 15), "The fixture inbox didn't sync")
        XCTAssertTrue(element(app, "splash-view").disappears(within: 10), "The splash stayed")
        return app
    }

    /// Opens thread `threadID` and taps `action` on its message `messageID`; the sheet opens.
    @MainActor
    private func open(_ app: XCUIApplication, thread threadID: String, action: String) {
        element(app, "inbox-row-\(threadID)").tap()
        XCTAssertTrue(element(app, "thread-\(threadID)").appears(within: 10), "The thread didn't open")
        let button = app.buttons[action]
        XCTAssertTrue(button.appears(within: 10), "No \(action) button")
        button.tap()
        XCTAssertTrue(element(app, "compose-view").appears(within: 10), "The compose sheet didn't open")
    }

    /// Back to the inbox from a thread.
    @MainActor
    private func back(_ app: XCUIApplication) {
        let back = app.buttons.matching(NSPredicate(format: "identifier == 'BackButton' OR label == 'Inbox'")).firstMatch
        XCTAssertTrue(back.appears(within: 5), "No back button")
        back.tap()
    }

    @MainActor
    private func field(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.textFields[id].exists ? app.textFields[id] : app.textViews[id]
    }

    /// The fake Gmail's last send: the thread it went into and the raw message, parsed.
    @MainActor
    private func lastSent(_ app: XCUIApplication) throws -> (thread: String, mail: SentMail) {
        let label = element(app, "fake-gmail-sent")
        let value = try XCTUnwrap(label.value as? String)
        let parts = value.split(separator: " ", maxSplits: 1).map(String.init)
        XCTAssertEqual(parts.count, 2, "Got: \(value.prefix(80))")
        let raw = try XCTUnwrap(Data(base64Encoded: parts[1]).flatMap { String(data: $0, encoding: .utf8) })
        return (parts[0], try XCTUnwrap(SentMail(raw)))
    }

    /// FR-22, FR-24, FR-20: a reply to the fixture mail sent to the alias opens from the alias with the quote below
    /// the cursor, reaches the fake Gmail from the alias with the threading headers and in the thread, and after the
    /// next sync shows in that thread, not as a row of its own.
    @MainActor
    func testFR24AReplyToTheAliasGoesFromTheAliasIntoItsThread() throws {
        let app = start()
        open(app, thread: "t-alias", action: "message-reply-m-alias-1")
        XCTAssertTrue(app.buttons.matching(identifier: "compose-from").firstMatch
            .holds(NSPredicate(format: "value == %@", "sam.alias@example.com"), within: 10),
                      "The reply isn't from the alias")
        // A reply opens with its subject collapsed: the To summary and the message show, and no subject row.
        XCTAssertEqual(element(app, "compose-to-summary").value as? String, "ada@example.com")
        XCTAssertFalse(element(app, "compose-subject-row").exists, "The reply opened with its subject row")
        // The cursor is in the body, above the quote: typing with no tap writes at its start.
        XCTAssertTrue(app.keyboards.firstMatch.appears(within: 5), "The body isn't ready to type in")
        app.typeText("Sending it tonight.")
        let body = field(app, "compose-body")
        XCTAssertTrue((body.value as? String)?.hasPrefix("Sending it tonight.\n\nOn ") == true,
                      "Got: \(String(describing: body.value))")
        // Expanding the recipients shows the subject row.
        element(app, "compose-to-summary").tap()
        XCTAssertTrue(app.textFields["compose-subject"].appears(within: 5), "Expanding To didn't show the subject")
        XCTAssertEqual(field(app, "compose-subject").value as? String, "Re: Plans for the spring fair")
        // To's recipient is a chip, read as its address (PILLAR-208).
        XCTAssertEqual(element(app, "compose-to-chip-0").value as? String, "ada@example.com")
        XCTAssertFalse(element(app, "compose-to-chip-1").exists)
        screenshot(app, "reply-filled")

        let send = app.buttons["compose-send"]
        XCTAssertTrue(send.holds(NSPredicate(format: "isEnabled == true"), within: 10))
        send.tap()
        XCTAssertTrue(element(app, "compose-view").disappears(within: 15), "The sheet didn't close after the send")
        XCTAssertTrue(element(app, "fake-gmail-sent").holds(NSPredicate(format: "label == %@", "sent=1"), within: 10))

        let (thread, mail) = try lastSent(app)
        XCTAssertEqual(thread, "t-alias")
        XCTAssertEqual(mail.header("From"), "Sam at Work <sam.alias@example.com>")
        XCTAssertEqual(mail.header("To"), "ada@example.com")
        XCTAssertEqual(mail.header("Subject"), "Re: Plans for the spring fair")
        XCTAssertEqual(mail.header("In-Reply-To"), "<m-alias-1@mail.example.com>")
        XCTAssertEqual(mail.header("References")?.split(separator: " "),
                       ["<plans-0@mail.example.com>", "<m-alias-1@mail.example.com>"])
        XCTAssertTrue(mail.body.hasPrefix("Sending it tonight.\r\n\r\nOn "), "Got: \(mail.body.prefix(60))")
        XCTAssertTrue(mail.body.contains("Ada Fernsby <ada@example.com> wrote:\r\n> Could you send me the stall list"),
                      "No quote in: \(mail.body)")

        // FR-20: after the next sync the reply is in its thread, and no row of its own.
        back(app)
        let list = element(app, "root-view")
        XCTAssertTrue(list.appears(within: 10))
        let top = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2))
        top.press(forDuration: 0.1, thenDragTo: top.withOffset(CGVector(dx: 0, dy: 400)))
        let row = element(app, "inbox-row-t-alias")
        XCTAssertTrue(row.holds(NSPredicate(format: "label CONTAINS %@", "Ada Fernsby, Sam at Work"), within: 30),
                      "The reply didn't join the thread's row: \(row.label)")
        XCTAssertFalse(element(app, "inbox-row-t-sent-1").exists, "The reply made a row of its own")
        row.tap()
        XCTAssertTrue(element(app, "message-body-m-sent-1").appears(within: 10), "The reply isn't in its thread")
        XCTAssertTrue(element(app, "message-body-m-alias-1").exists)
        screenshot(app, "reply-in-thread")
        back(app)
    }

    /// FR-24: a forward to a new address opens with the original under its headers, and reaches the fake Gmail as a
    /// new thread with no threading headers.
    @MainActor
    func testFR24AForwardGoesToANewAddressAsANewThread() throws {
        let app = start()
        open(app, thread: "t-lunch", action: "message-forward-m-lunch-1")
        XCTAssertEqual(field(app, "compose-subject").value as? String, "Fwd: Lunch on Friday")
        let body = field(app, "compose-body")
        XCTAssertTrue((body.value as? String)?.contains("From: Ada Fernsby <ada@example.com>") == true,
                      "Got: \(String(describing: body.value))")
        // The cursor is in To.
        XCTAssertTrue(app.keyboards.firstMatch.appears(within: 5), "To isn't ready to type in")
        app.typeText("dev@example.com")
        XCTAssertEqual(field(app, "compose-to").value as? String, "dev@example.com")
        screenshot(app, "forward-filled")

        let send = app.buttons["compose-send"]
        XCTAssertTrue(send.holds(NSPredicate(format: "isEnabled == true"), within: 10))
        send.tap()
        XCTAssertTrue(element(app, "compose-view").disappears(within: 15), "The sheet didn't close after the send")
        XCTAssertTrue(element(app, "fake-gmail-sent").holds(NSPredicate(format: "label == %@", "sent=1"), within: 10))

        let (thread, mail) = try lastSent(app)
        XCTAssertTrue(thread.hasPrefix("t-sent-"), "The forward went into thread \(thread)")
        XCTAssertEqual(mail.header("To"), "dev@example.com")
        XCTAssertEqual(mail.header("Subject"), "Fwd: Lunch on Friday")
        XCTAssertNil(mail.header("In-Reply-To"))
        XCTAssertNil(mail.header("References"))
        XCTAssertTrue(mail.body.contains("From: Ada Fernsby <ada@example.com>\r\nDate: "), "Got: \(mail.body)")
        XCTAssertTrue(mail.body.contains("Are we still on for lunch on Friday?"), "Got: \(mail.body)")
        back(app)
    }

    /// FR-24: a forward of the fixture receipt opens with its two attachments as rows, fetches them at Send, and the
    /// fake Gmail receives each with exactly the original's bytes, type and name.
    @MainActor
    func testFR24AForwardCarriesTheOriginalsAttachmentsByteForByte() throws {
        let app = start()
        open(app, thread: "t-receipt", action: "message-forward-m-receipt-1")
        let first = element(app, "compose-attachment-0")
        XCTAssertTrue(first.appears(within: 10), "The forward has no attachment rows")
        XCTAssertTrue(first.label.contains("receipt.txt"), "Got: \(first.label)")
        XCTAssertTrue(element(app, "compose-attachment-1").label.contains("voucher.png"))
        XCTAssertTrue(app.keyboards.firstMatch.appears(within: 5), "To isn't ready to type in")
        app.typeText("dev@example.com")
        screenshot(app, "forward-with-attachments")

        let send = app.buttons["compose-send"]
        XCTAssertTrue(send.holds(NSPredicate(format: "isEnabled == true"), within: 10))
        send.tap()
        XCTAssertTrue(element(app, "compose-view").disappears(within: 15), "The sheet didn't close after the send")
        XCTAssertTrue(element(app, "fake-gmail-sent").holds(NSPredicate(format: "label == %@", "sent=1"), within: 10))

        let (thread, mail) = try lastSent(app)
        XCTAssertTrue(thread.hasPrefix("t-sent-"))
        XCTAssertEqual(mail.header("Subject"), "Fwd: Your receipt for December")
        XCTAssertEqual(mail.attachments.map(\.filename), ["receipt.txt", "voucher.png"])
        XCTAssertEqual(mail.attachments.map(\.mimeType), ["text/plain", "image/png"])
        // The fixture's bytes, kept in step with `FakeGmailServer`'s receipt.
        XCTAssertEqual(mail.attachments.first?.data, Data("Made-up receipt\nOne lunch voucher: $18.00\n".utf8))
        XCTAssertEqual(mail.attachments.last?.data, FixtureBytes.logo)
        back(app)
    }

    /// Leaves a new mail to dev@example.com kept as a draft, from the inbox.
    @MainActor
    private func keepADraft(_ app: XCUIApplication) {
        app.buttons["compose-button"].tap()
        let carryOn = app.buttons["Continue Draft"]
        if carryOn.appears(within: 2) { carryOn.tap() }
        XCTAssertTrue(element(app, "compose-view").appears(within: 10), "The compose sheet didn't open")
        let to = field(app, "compose-to")
        to.tap()
        to.typeText("dev@example.com")
        app.buttons["compose-cancel"].tap()
        let keep = app.buttons["Keep Draft"]
        XCTAssertTrue(keep.appears(within: 5), "Cancel didn't offer to keep the draft")
        keep.tap()
        XCTAssertTrue(element(app, "compose-view").disappears(within: 5))
    }

    /// Reply with a draft already kept: the kept draft is offered first. Discard Draft opens the reply, filled in;
    /// Continue Draft opens the kept mail instead.
    @MainActor
    func testAReplyWithADraftKeptOffersTheDraftFirst() {
        let app = start()
        keepADraft(app)
        element(app, "inbox-row-t-alias").tap()
        XCTAssertTrue(element(app, "thread-t-alias").appears(within: 10), "The thread didn't open")
        let reply = app.buttons["message-reply-m-alias-1"]
        XCTAssertTrue(reply.appears(within: 10), "No Reply button")

        reply.tap()
        let discard = app.buttons["Discard Draft"]
        XCTAssertTrue(discard.appears(within: 5), "The kept draft wasn't offered")
        discard.tap()
        let sheet = element(app, "compose-view")
        XCTAssertTrue(sheet.appears(within: 10), "Discard Draft opened no sheet")
        XCTAssertEqual(element(app, "compose-to-summary").value as? String, "ada@example.com")
        // The reply is as it opened, so Cancel closes it without asking.
        app.buttons["compose-cancel"].tap()
        XCTAssertTrue(sheet.disappears(within: 5), "Cancel asked about an untouched reply")

        back(app)
        keepADraft(app)
        element(app, "inbox-row-t-alias").tap()
        XCTAssertTrue(reply.appears(within: 10), "No Reply button")
        reply.tap()
        let carryOn = app.buttons["Continue Draft"]
        XCTAssertTrue(carryOn.appears(within: 5), "The kept draft wasn't offered")
        carryOn.tap()
        XCTAssertTrue(sheet.appears(within: 10), "Continue Draft opened no sheet")
        XCTAssertEqual(element(app, "compose-to-summary").value as? String, "dev@example.com")
        app.buttons["compose-cancel"].tap()
        app.buttons["Discard Draft"].tap()
        XCTAssertTrue(sheet.disappears(within: 5))
        back(app)
    }
}
