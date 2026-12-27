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

    @MainActor
    private func chip(_ app: XCUIApplication, _ index: Int) -> XCUIElement {
        element(app, "compose-to-chip-\(index)")
    }

    /// To's chips, in order, each read as the address VoiceOver reads as its value.
    @MainActor
    private func chips(_ app: XCUIApplication) -> [String] {
        Array((0..<12).lazy.map { self.chip(app, $0) }.prefix { $0.exists }).compactMap { $0.value as? String }
    }

    /// The goal's check 2 (PILLAR-205, PILLAR-208): after a sync, with a message already written and the fake Gmail
    /// offline, "may" in To lists both Maya Chens and May Patel, each with its full address, under To and in place of
    /// the subject. A tap on a row makes that person a chip and keeps the cursor in To; with both Maya Chens as chips
    /// each shows its address. Backspace in the empty entry selects the last chip and a second removes it. Another
    /// recipient is added, then the first chip is edited to another address: the message is unchanged, and To holds
    /// the two final addresses.
    @MainActor
    func testTwoMayaChensShowOfflineAndTheFirstCanBeEditedWithoutLosingTheBody() {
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
        // The message first.
        let body = app.textFields["compose-body"]
        XCTAssertTrue(body.appears(within: 5), "No message field")
        body.tap()
        let message = "Hi Maya,\nCoffee at ten on Saturday?"
        body.typeText(message)
        XCTAssertTrue(body.holds(NSPredicate(format: "value == %@", message), within: 5),
                      "The message reads \(String(describing: body.value))")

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

        // A tap makes the person a chip, by name, and leaves the cursor in To after it.
        row(app, 0).tap()
        XCTAssertTrue(row(app, 0).disappears(within: 5), "The suggestions stayed after a tap")
        XCTAssertEqual(chips(app), ["maya@example.com"])
        XCTAssertEqual(chip(app, 0).label, "Maya Chen")
        XCTAssertTrue(to.value(forKey: "hasKeyboardFocus") as? Bool ?? false, "To lost the cursor")
        XCTAssertEqual(to.value as? String ?? "", "", "The entry kept text after the pick")
        XCTAssertFalse(element(app, "compose-invalid-to").exists, "The picked address isn't taken as one")

        // The other Maya Chen: two chips of one name each show their address. The first is in the mail now, so the
        // list leaves her out (PILLAR-209): the other Maya Chen leads it.
        to.typeText("may")
        XCTAssertTrue(row(app, 0).holds(NSPredicate(format: "label == %@", "Maya Chen, mchen@studio.example.com")),
                      "Got: \(row(app, 0).label)")
        XCTAssertEqual(row(app, 1).label, "May Patel, may@example.com")
        XCTAssertFalse(row(app, 2).exists, "A person already in To was suggested")
        row(app, 0).tap()
        XCTAssertTrue(row(app, 0).disappears(within: 5), "The suggestions stayed after a tap")
        XCTAssertEqual(chips(app), ["maya@example.com", "mchen@studio.example.com"])
        XCTAssertEqual(chip(app, 0).label, "maya@example.com")
        XCTAssertEqual(chip(app, 1).label, "mchen@studio.example.com")
        screenshot(app, "two-maya-chens")

        // Backspace in the empty entry selects the last chip, and a second removes it.
        to.typeText(XCUIKeyboardKey.delete.rawValue)
        XCTAssertTrue(chip(app, 1).holds(NSPredicate(format: "isSelected == true")), "Backspace didn't select")
        XCTAssertEqual(chips(app).count, 2)
        to.typeText(XCUIKeyboardKey.delete.rawValue)
        XCTAssertTrue(chip(app, 1).disappears(within: 5), "A second Backspace didn't remove the chip")
        XCTAssertEqual(chips(app), ["maya@example.com"])
        XCTAssertEqual(chip(app, 0).label, "Maya Chen", "One Maya Chen left doesn't show her name")

        // Another recipient, typed and ended with a comma.
        to.typeText("ada@example.com,")
        XCTAssertTrue(chip(app, 1).appears(within: 5), "A comma didn't make a chip")
        XCTAssertEqual(chips(app), ["maya@example.com", "ada@example.com"])

        // A tap selects the first chip, and a second turns it back into text in the entry, at its place.
        chip(app, 0).tap()
        XCTAssertTrue(chip(app, 0).holds(NSPredicate(format: "isSelected == true")), "A tap didn't select")
        chip(app, 0).tap()
        XCTAssertTrue(to.holds(NSPredicate(format: "value == %@", "maya@example.com")),
                      "The entry reads \(String(describing: to.value))")
        XCTAssertEqual(chips(app), ["ada@example.com"])
        // Before the other chip, in reading order: on its line, or a line above it.
        let entryFrame = to.frame, adaFrame = chip(app, 0).frame
        XCTAssertTrue(entryFrame.maxY <= adaFrame.minY || (entryFrame.minY < adaFrame.maxY && entryFrame.minX < adaFrame.minX),
                      "The edited text isn't in the first chip's place: \(entryFrame), \(adaFrame)")
        to.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: "maya@example.com".count))
        to.typeText("maya.chen@example.com\n")
        XCTAssertTrue(app.textFields["compose-subject"].holds(NSPredicate(format: "hasKeyboardFocus == true")),
                      "Next didn't move on to the subject")
        // With the cursor out of the recipient fields To is its summary, which VoiceOver reads as every address.
        let summary = app.buttons["compose-to-summary"]
        XCTAssertTrue(summary.appears(within: 5), "To didn't collapse once the cursor left it")
        XCTAssertEqual(summary.value as? String, "maya.chen@example.com, ada@example.com")
        XCTAssertTrue(body.holds(NSPredicate(format: "value == %@", message), within: 5),
                      "The message changed: \(String(describing: body.value))")
        screenshot(app, "edited-chip")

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

    /// To's, Cc's or Bcc's chips, in order, each read as the address VoiceOver reads as its value.
    @MainActor
    private func chips(_ app: XCUIApplication, in field: String) -> [String] {
        Array((0..<12).lazy.map { self.element(app, "compose-\(field)-chip-\($0)") }.prefix { $0.exists })
            .compactMap { $0.value as? String }
    }

    /// Pastes the pasteboard into `field`, which has the cursor, through the app's UI-test hook
    /// (`SharedApp.paste()`): UIKit's own `paste(_:)` on the field's text view, the path the edit menu's Paste and
    /// Command-V take too, once the field's key handler is in front of it. Neither gesture was steady: the edit menu
    /// didn't come up in some full runs, and Command-V's paste of the runner's pasteboard was, in some runs alone,
    /// sent for the system's paste permission, which a test can't answer, and denied silently. `scripts/test-ios`
    /// grants the app paste permission instead.
    @MainActor
    private func paste(_ app: XCUIApplication, into field: XCUIElement) {
        XCTAssertTrue(field.holds(NSPredicate(format: "hasKeyboardFocus == true"), within: 5),
                      "The field hasn't the cursor to paste into")
        SharedApp.paste()
    }

    /// PILLAR-209: a pasted list with a repeat and a malformed entry makes chips for the rest, in order; the repeat
    /// is refused with a message in the secondary style naming where it is, and the malformed entry stays, with Send
    /// off. An address added to Cc and one to Bcc, then the malformed entry corrected, turns Send on; the kept draft,
    /// reopened, reads the same in all three fields.
    @MainActor
    func testAPastedListDropsADuplicateKeepsAMalformedEntryAndSurvivesReopen() {
        let app = SharedApp.launch(auth: "signed-in", gmail: "recipients")
        XCTAssertTrue(element(app, "inbox-row-t-lunch").appears(within: 15), "The recipients mail didn't sync")
        app.buttons["compose-button"].tap()
        let to = app.textFields["compose-to"]
        XCTAssertTrue(to.appears(within: 10), "The compose sheet didn't open")
        // The sheet opens with the cursor in To. A tap on it then would bring up the edit menu, over the message.
        if !to.holds(NSPredicate(format: "hasKeyboardFocus == true"), within: 3) { to.tap() }
        UIPasteboard.general.string = "ada@example.com\nbruno@example.com\nADA@example.com\nnot-an-address\n"
        paste(app, into: to)

        XCTAssertTrue(element(app, "compose-to-chip-2").appears(within: 10), "The pasted list made no chips")
        XCTAssertEqual(chips(app, in: "to"), ["ada@example.com", "bruno@example.com", "not-an-address"])
        let notice = element(app, "compose-notice-to")
        XCTAssertTrue(notice.appears(within: 5), "No message for the repeated address")
        XCTAssertEqual(notice.label, "ADA@example.com is already in To")
        XCTAssertTrue(element(app, "compose-invalid-to").exists, "The malformed entry isn't marked")
        let send = app.buttons["compose-send"]
        XCTAssertFalse(send.isEnabled, "Send is on with a malformed entry")
        screenshot(app, "pasted-list-duplicate-and-malformed")

        app.buttons["compose-copy-fields"].tap()
        let cc = app.textFields["compose-cc"]
        XCTAssertTrue(cc.appears(within: 5), "Cc didn't open")
        cc.tap()
        cc.typeText("cleo@example.com,")
        let bcc = app.textFields["compose-bcc"]
        bcc.tap()
        bcc.typeText("dev@example.com,")
        XCTAssertEqual(chips(app, in: "cc"), ["cleo@example.com"])
        XCTAssertEqual(chips(app, in: "bcc"), ["dev@example.com"])
        // An address in another field is refused too, and says where it is.
        bcc.typeText("cleo@example.com,")
        XCTAssertEqual(chips(app, in: "bcc"), ["dev@example.com"])
        XCTAssertEqual(element(app, "compose-notice-bcc").label, "cleo@example.com is already in Cc")
        XCTAssertFalse(send.isEnabled, "Send turned on before the malformed entry was corrected")

        // Correct it: a tap selects the chip, a second makes it text again.
        let bad = element(app, "compose-to-chip-2")
        bad.tap()
        bad.tap()
        app.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: "not-an-address".count))
        app.typeText("dana@example.com,")
        XCTAssertEqual(chips(app, in: "to"), ["ada@example.com", "bruno@example.com", "dana@example.com"])
        XCTAssertTrue(send.holds(NSPredicate(format: "isEnabled == true"), within: 10), "Send stayed off")

        app.buttons["compose-cancel"].tap()
        app.buttons["Keep Draft"].tap()
        XCTAssertTrue(element(app, "compose-view").disappears(within: 5))
        app.buttons["compose-button"].tap()
        let carryOn = app.buttons["Continue Draft"]
        XCTAssertTrue(carryOn.appears(within: 5), "The kept draft wasn't offered")
        carryOn.tap()
        let summary = app.buttons["compose-to-summary"]
        XCTAssertTrue(summary.appears(within: 10), "The reopened draft's To isn't a summary")
        summary.tap()
        XCTAssertTrue(element(app, "compose-to-chip-2").appears(within: 5), "To didn't expand")
        if !app.textFields["compose-cc"].exists { app.buttons["compose-copy-fields"].tap() }
        XCTAssertTrue(app.textFields["compose-bcc"].appears(within: 5), "Cc and Bcc didn't open")
        XCTAssertEqual(chips(app, in: "to"), ["ada@example.com", "bruno@example.com", "dana@example.com"])
        XCTAssertEqual(chips(app, in: "cc"), ["cleo@example.com"])
        XCTAssertEqual(chips(app, in: "bcc"), ["dev@example.com"])
        XCTAssertFalse(element(app, "compose-notice-to").exists, "A reopened draft showed a message")
        closeWithoutKeeping(app)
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
        XCTAssertTrue(row(app, 0).disappears(within: 5), "The suggestions stayed after a tap")
        XCTAssertEqual(chips(app), ["maya.okafor@example.com"], "The contact isn't a chip in To")
        XCTAssertEqual(app.textFields["compose-to"].value as? String ?? "", "", "The entry kept text after the pick")
        closeWithoutKeeping(app)
    }

    /// Each row has the person's avatar (PILLAR-288): Bruno's photo, the newsletter's icon for a person at its domain
    /// once its verified mail was opened, and the shop's initials. A row is still read as the name, then the address.
    @MainActor
    func testEachSuggestionShowsAPhotoACompanysIconOrInitials() {
        let app = SharedApp.launch(auth: "signed-in", gmail: "recipients", arguments: ["--pillar-fake-contacts=allowed"])
        let news = element(app, "inbox-row-t-news")
        XCTAssertTrue(news.appears(within: 15), "The newsletter didn't appear")
        news.tap()
        let thread = element(app, "thread-t-news")
        XCTAssertTrue(thread.appears(within: 10), "The newsletter didn't open")
        XCTAssertTrue(thread.descendants(matching: .any)["sender-domain-icon"].appears(within: 10), "No icon came")
        let back = app.buttons.matching(NSPredicate(format: "identifier == 'BackButton' OR label == 'Inbox'")).firstMatch
        XCTAssertTrue(back.appears(within: 5), "No back button")
        back.tap()

        let compose = app.buttons["compose-button"]
        XCTAssertTrue(compose.appears(within: 10), "No New Mail button")
        compose.tap()
        let to = app.textFields["compose-to"]
        XCTAssertTrue(to.appears(within: 10), "The compose sheet didn't open")
        to.tap()
        to.typeText("b")
        let avatars = ["sender-contact-photo", "sender-domain-icon", "sender-avatar"]
        for (label, avatar) in [
            ("Bruno Quill, bruno@example.com", avatars[0]),
            ("Bea Thornton, bea@gazette.example.com", avatars[1]),
            ("Billing, billing@shop.example.com", avatars[2]),
        ] {
            let row = app.buttons.matching(NSPredicate(
                format: "identifier BEGINSWITH 'compose-suggestion-' AND label == %@", label)).firstMatch
            XCTAssertTrue(row.appears(within: 10), "No row reads \(label)")
            let shown = row.descendants(matching: .any).matching(identifier: avatar)
            XCTAssertTrue(shown.firstMatch.appears(within: 10), "No \(avatar) in \(label)")
            XCTAssertEqual(shown.firstMatch.frame.width, 40, accuracy: 0.5)
            let every = avatars.reduce(0) { $0 + row.descendants(matching: .any).matching(identifier: $1).count }
            XCTAssertEqual(every, 1, "More than one avatar in \(label)")
        }
        screenshot(app, "suggestions-avatars")
        closeWithoutKeeping(app)
    }

    /// Next from To, Cc and Bcc with the list and its "Suggest from Contacts" row showing moves on to the row the
    /// list covers, and keeps the entry as typed, as the field's chip.
    @MainActor
    func testNextFromEachFieldWithTheListShowingMovesOn() {
        let app = typeMay(contacts: "not-asked")
        let copyFields = app.buttons["compose-copy-fields"]
        XCTAssertTrue(copyFields.appears(within: 5), "No Cc/Bcc control")
        app.typeText("\n")
        XCTAssertTrue(app.textFields["compose-subject"].holds(NSPredicate(format: "hasKeyboardFocus == true")),
                      "Next in To didn't move on to the subject")
        XCTAssertFalse(row(app, 0).exists, "The suggestions stayed after Next in To")
        XCTAssertEqual(chips(app), ["may"], "To lost its entry")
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
            XCTAssertEqual(element(app, "\(id)-chip-0").value as? String, "may", "\(id) lost its entry")
        }
        // Back to Cc, and Next and Return again: each field's keys still work on its own text view (PILLAR-208).
        app.textFields["compose-cc"].tap()
        for (id, next) in [("compose-cc", "compose-bcc"), ("compose-bcc", "compose-subject")] {
            app.typeText("zed\n")
            XCTAssertTrue(app.textFields[next].holds(NSPredicate(format: "hasKeyboardFocus == true")),
                          "Next in \(id) the second time didn't move on to \(next)")
            XCTAssertEqual(element(app, "\(id)-chip-1").value as? String, "zed", "\(id) lost its second entry")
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
