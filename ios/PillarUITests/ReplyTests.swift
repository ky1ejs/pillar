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

    // MARK: The Focus layout (decision 0090)

    /// Attaches the next made-up file through the Debug-only hook in the attachment bar: "Café notes.txt", then
    /// "Hall plan.png", in turn (`ComposeModel.attachTestFile`).
    @MainActor
    private func attachTestFile(_ app: XCUIApplication) {
        let hook = app.buttons["compose-attach-test-file"]
        XCTAssertTrue(hook.appears(within: 5), "No Debug attach hook in the attachment bar")
        hook.tap()
    }

    /// Whether `field` has the keyboard's cursor.
    @MainActor
    private func hasKeyboardFocus(_ field: XCUIElement) -> Bool {
        field.value(forKey: "hasKeyboardFocus") as? Bool ?? false
    }

    /// Cancels the sheet and keeps its draft.
    @MainActor
    private func keepDraft(_ app: XCUIApplication) {
        app.buttons["compose-cancel"].tap()
        let keep = app.buttons["Keep Draft"]
        XCTAssertTrue(keep.appears(within: 5), "Cancel didn't offer to keep the draft")
        keep.tap()
        XCTAssertTrue(element(app, "compose-view").disappears(within: 5), "The sheet didn't close")
    }

    /// Taps `action` in the open thread, which offers the kept draft first, and continues it.
    @MainActor
    private func continueDraft(_ app: XCUIApplication, from action: String) {
        let button = app.buttons[action]
        XCTAssertTrue(button.appears(within: 10), "No \(action) button")
        button.tap()
        let carryOn = app.buttons["Continue Draft"]
        XCTAssertTrue(carryOn.appears(within: 5), "The kept draft wasn't offered")
        carryOn.tap()
        XCTAssertTrue(element(app, "compose-view").appears(within: 10), "Continue Draft opened no sheet")
    }

    /// The goal's check 4 (PILLAR-211): a reply to the fixture mail sent to the alias, written with no tap in the
    /// message, opens from the alias with the cursor above the quote and the subject collapsed. A typed line, an image
    /// and a file are kept through Keep Draft and a reopen with the fake Gmail offline: the sender, the recipients,
    /// the line above the quote and both previews come back as they were, and the cursor is again above the quote.
    /// Send offline keeps the whole mail: since decision 0088 a mail Gmail certainly didn't get is queued, not
    /// refused, and the sheet shows it as it was with the queued notice. On reconnect the fake Gmail receives it from
    /// the alias, in its thread, with the line above the quote and both attachments.
    @MainActor
    func testFocusReplyToAnAliasKeepsItsPhotoAndFileThroughAnOfflineReopen() throws {
        defer { SharedApp.endLaunch() }
        _ = start()
        // Offline, on the store the sync left.
        let app = SharedApp.start(auth: "signed-in", gmail: "offline", keepStore: true)
        XCTAssertTrue(element(app, "inbox-row-t-alias").appears(within: 15), "The stored inbox didn't show")
        XCTAssertTrue(element(app, "splash-view").disappears(within: 10), "The splash stayed")
        open(app, thread: "t-alias", action: "message-reply-m-alias-1")

        let from = app.buttons.matching(identifier: "compose-from").firstMatch
        XCTAssertTrue(from.holds(NSPredicate(format: "value == %@", "sam.alias@example.com"), within: 10),
                      "The reply isn't from the alias")
        XCTAssertEqual(element(app, "compose-to-summary").value as? String, "ada@example.com")
        XCTAssertFalse(element(app, "compose-subject-row").exists, "The reply opened with its subject row")
        // No tap in the message: the cursor is already at its start, above the quote.
        XCTAssertTrue(app.keyboards.firstMatch.appears(within: 5), "The body isn't ready to type in")
        let line = "The stall list and the hall plan are attached."
        app.typeText(line)
        let body = field(app, "compose-body")
        XCTAssertTrue(body.holds(NSPredicate(format: "value BEGINSWITH %@", line + "\n\nOn "), within: 5),
                      "Got: \(String(describing: body.value))")
        let written = try XCTUnwrap(body.value as? String)

        attachTestFile(app)
        attachTestFile(app)
        let file = element(app, "compose-attachment-0")
        let image = element(app, "compose-attachment-1")
        XCTAssertTrue(image.appears(within: 5), "The image has no preview")
        XCTAssertTrue(file.label.hasPrefix("Café notes.txt, "), "Got: \(file.label)")
        XCTAssertTrue(image.label.hasPrefix("Hall plan.png, "), "Got: \(image.label)")
        let previews = [file.label, image.label]
        screenshot(app, "reply-offline-written")

        // Kept, closed and reopened, still offline.
        keepDraft(app)
        continueDraft(app, from: "message-reply-m-alias-1")
        XCTAssertTrue(from.holds(NSPredicate(format: "value == %@", "sam.alias@example.com"), within: 10),
                      "The reopened reply isn't from the alias")
        XCTAssertEqual(element(app, "compose-to-summary").value as? String, "ada@example.com")
        XCTAssertFalse(element(app, "compose-subject-row").exists, "The reopened reply shows its subject row")
        XCTAssertTrue(body.holds(NSPredicate(format: "value == %@", written), within: 5),
                      "Got: \(String(describing: body.value))")
        XCTAssertTrue(image.appears(within: 5), "The reopened reply lost its image")
        XCTAssertEqual([file.label, image.label], previews)
        XCTAssertFalse(element(app, "compose-attachment-2").exists)
        // The cursor is where a reply puts it: typing with no tap writes at the message's start again.
        XCTAssertTrue(app.keyboards.firstMatch.appears(within: 5), "The reopened reply's body isn't ready to type in")
        XCTAssertTrue(hasKeyboardFocus(body), "The reopened reply's cursor isn't in the message")
        app.typeText("Hi Ada. ")
        XCTAssertTrue(body.holds(NSPredicate(format: "value == %@", "Hi Ada. " + written), within: 5),
                      "Got: \(String(describing: body.value))")
        screenshot(app, "reply-offline-reopened")

        // Send offline: queued, with every field as it was.
        let send = app.buttons["compose-send"]
        XCTAssertTrue(send.holds(NSPredicate(format: "isEnabled == true"), within: 10))
        send.tap()
        let status = app.staticTexts["compose-status"]
        XCTAssertTrue(status.appears(within: 15), "Send offline said nothing")
        XCTAssertTrue(status.label.contains("Mail queued"), "Got: \(status.label)")
        XCTAssertEqual(from.value as? String, "sam.alias@example.com")
        XCTAssertEqual([file.label, image.label], previews)
        XCTAssertTrue(sends(app, are: 0), "The fake Gmail took mail while offline")
        screenshot(app, "reply-offline-queued")
        app.buttons["compose-cancel"].tap()
        XCTAssertTrue(element(app, "compose-view").disappears(within: 5), "Done didn't close the sheet")

        // Reconnect: the queued reply goes, whole.
        let online = SharedApp.launch(auth: "signed-in", gmail: "fixture", keepStore: true)
        XCTAssertTrue(sends(online, are: 1), "Reconnect didn't deliver the queued reply")
        let (thread, mail) = try lastSent(online)
        XCTAssertEqual(thread, "t-alias")
        XCTAssertEqual(mail.header("From"), "Sam at Work <sam.alias@example.com>")
        XCTAssertEqual(mail.header("To"), "ada@example.com")
        XCTAssertEqual(mail.header("In-Reply-To"), "<m-alias-1@mail.example.com>")
        XCTAssertTrue(mail.body.hasPrefix("Hi Ada. " + line + "\r\n\r\nOn "), "Got: \(mail.body.prefix(80))")
        XCTAssertEqual(mail.attachments.map(\.filename), ["Café notes.txt", "Hall plan.png"])
        XCTAssertEqual(mail.attachments.first?.data, FixtureBytes.notes)
        XCTAssertEqual(mail.attachments.last?.data, FixtureBytes.logo)
    }

    /// The fake Gmail's sends since the scenario began, as the app shows them.
    @MainActor
    private func sends(_ app: XCUIApplication, are count: Int, within timeout: TimeInterval = 10) -> Bool {
        element(app, "fake-gmail-sent").holds(NSPredicate(format: "label == %@", "sent=\(count)"), within: timeout)
    }

    /// PILLAR-211: a forward opens in To, with its subject row showing and the original's attachments as previews
    /// under the message. Kept and reopened, it opens the same way. A kept new mail opens with no field chosen and To
    /// as its summary, as it always has (`ComposeModel.openingField`); a kept reply is covered by
    /// `testFocusReplyToAnAliasKeepsItsPhotoAndFileThroughAnOfflineReopen`.
    @MainActor
    func testFocusAKeptForwardAndNewMailReopenWhereTheirKindPutsTheCursor() {
        let app = start()
        open(app, thread: "t-receipt", action: "message-forward-m-receipt-1")
        let to = field(app, "compose-to")
        XCTAssertTrue(app.keyboards.firstMatch.appears(within: 5), "To isn't ready to type in")
        XCTAssertTrue(hasKeyboardFocus(to), "The forward didn't open in To")
        XCTAssertTrue(element(app, "compose-subject-row").exists, "The forward has no subject row")
        let body = field(app, "compose-body")
        let first = element(app, "compose-attachment-0")
        XCTAssertTrue(first.appears(within: 5), "The forward has no previews")
        XCTAssertGreaterThanOrEqual(first.frame.minY, body.frame.maxY - 1, "The previews aren't under the message")
        XCTAssertTrue(element(app, "compose-attachment-1").exists)
        // The comma commits the address: an uncommitted entry reopens as the entry, not a chip (0184).
        app.typeText("dev@example.com,")
        keepDraft(app)

        continueDraft(app, from: "message-forward-m-receipt-1")
        XCTAssertTrue(app.keyboards.firstMatch.appears(within: 5), "The reopened forward isn't ready to type in")
        XCTAssertTrue(hasKeyboardFocus(to), "The reopened forward didn't open in To")
        XCTAssertEqual(element(app, "compose-to-chip-0").value as? String, "dev@example.com")
        XCTAssertEqual(field(app, "compose-subject").value as? String, "Fwd: Your receipt for December")
        XCTAssertTrue(element(app, "compose-attachment-0").label.contains("receipt.txt"))
        XCTAssertTrue(element(app, "compose-attachment-1").label.contains("voucher.png"))
        screenshot(app, "forward-reopened")
        app.buttons["compose-cancel"].tap()
        app.buttons["Discard Draft"].tap()
        XCTAssertTrue(element(app, "compose-view").disappears(within: 5))
        back(app)

        keepADraft(app)
        app.buttons["compose-button"].tap()
        let carryOn = app.buttons["Continue Draft"]
        XCTAssertTrue(carryOn.appears(within: 5), "The kept draft wasn't offered")
        carryOn.tap()
        XCTAssertTrue(element(app, "compose-view").appears(within: 10), "Continue Draft opened no sheet")
        XCTAssertEqual(element(app, "compose-to-summary").value as? String, "dev@example.com")
        XCTAssertTrue(element(app, "compose-subject-row").exists, "The kept new mail has no subject row")
        XCTAssertFalse(app.keyboards.firstMatch.appears(within: 2), "The kept new mail opened with a cursor")
        app.buttons["compose-cancel"].tap()
        app.buttons["Discard Draft"].tap()
        XCTAssertTrue(element(app, "compose-view").disappears(within: 5))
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
        // The comma commits the address: an uncommitted entry reopens as the entry, not a chip (0184).
        to.typeText("dev@example.com,")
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
