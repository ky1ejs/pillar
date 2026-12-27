import XCTest

/// The sender's avatar in inbox rows and search results, on the fake Gmail. XCTest lists the parts of a row that
/// accessibility reads as one element, so it finds the avatar by its identifier though VoiceOver doesn't; the row's
/// own label is what is read.
final class AvatarTests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testAnInboxRowAndASearchResultShowTheAvatar() {
        let app = SharedApp.start(auth: "signed-in", gmail: "fixture")
        checkAvatar(in: "inbox-row-t-garden", of: app)
        attach(app, named: "avatars-inbox")

        let field = app.searchFields.firstMatch
        if !field.exists { app.buttons.matching(NSPredicate(format: "label == %@", "Search")).firstMatch.tap() }
        XCTAssertTrue(field.appears(within: 5), "No native search field")
        field.tap()
        // In four of the fixture's mails, from three people.
        field.typeText("the")
        checkAvatar(in: "search-row-t-garden", of: app)
        attach(app, named: "avatars-search")
    }

    /// Each message of an opened thread has its sender's avatar, 40 points across.
    @MainActor
    func testEachMessageInAThreadShowsTheAvatar() {
        let app = SharedApp.start(auth: "signed-in", gmail: "fixture")
        let row = app.descendants(matching: .any)["inbox-row-t-lunch"]
        XCTAssertTrue(row.appears(within: 15), "The fixture inbox didn't sync")
        row.tap()
        let thread = app.descendants(matching: .any)["thread-t-lunch"]
        XCTAssertTrue(thread.appears(within: 10), "The thread didn't open")
        let bodies = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'message-body-'"))
        XCTAssertTrue(bodies.firstMatch.appears(within: 10), "No message body")
        let avatars = thread.descendants(matching: .any).matching(identifier: "sender-avatar")
        XCTAssertEqual(avatars.count, bodies.count, "Not one avatar for each of the \(bodies.count) messages")
        XCTAssertGreaterThanOrEqual(avatars.count, 2)
        for index in 0..<avatars.count {
            XCTAssertEqual(avatars.element(boundBy: index).frame.width, 40, accuracy: 0.5)
        }
        attach(app, named: "avatars-thread")
    }

    /// Opening a company's verified mail gets its icon, which shows in the open thread, then on its row, in the inbox
    /// and in a search (decision 0106). A mail that failed the check keeps its initials, opened or not.
    @MainActor
    func testACompanysIconShowsOnceItsMailIsOpened() {
        let app = SharedApp.start(auth: "signed-in", gmail: "fixture")
        let news = app.descendants(matching: .any)["inbox-row-t-news"]
        XCTAssertTrue(news.appears(within: 15), "The newsletter didn't appear")
        XCTAssertEqual(avatars("sender-avatar", in: news).count, 1)
        XCTAssertEqual(avatars("sender-domain-icon", in: news).count, 0, "The icon shows before the mail is opened")

        openAndGoBack("t-news", avatar: "sender-domain-icon", in: app)
        let icon = avatars("sender-domain-icon", in: news).firstMatch
        XCTAssertTrue(icon.appears(within: 10), "The row shows no icon")
        XCTAssertEqual(icon.frame.width, 40, accuracy: 0.5)
        XCTAssertEqual(avatars("sender-avatar", in: news).count, 0)
        XCTAssertTrue(news.label.hasPrefix("Hollow Lane Gazette"), "Got: \(news.label)")
        attach(app, named: "domain-icon-inbox")

        openAndGoBack("t-receipt", avatar: "sender-avatar", in: app)
        let receipt = app.descendants(matching: .any)["inbox-row-t-receipt"]
        XCTAssertEqual(avatars("sender-avatar", in: receipt).count, 1)
        XCTAssertEqual(avatars("sender-domain-icon", in: receipt).count, 0)

        let field = app.searchFields.firstMatch
        if !field.exists { app.buttons.matching(NSPredicate(format: "label == %@", "Search")).firstMatch.tap() }
        XCTAssertTrue(field.appears(within: 5), "No native search field")
        field.tap()
        field.typeText("hollow")
        let result = app.descendants(matching: .any)["search-row-t-news"]
        XCTAssertTrue(result.appears(within: 15), "The search found nothing")
        XCTAssertTrue(avatars("sender-domain-icon", in: result).firstMatch.appears(within: 5), "The result shows no icon")
        attach(app, named: "domain-icon-search")
    }

    /// Mail from a company's subdomain shows the main domain's icon once opened, in the thread and on its row, and so does
    /// the row of verified mail from another subdomain that was never opened (decision 0131).
    @MainActor
    func testACompanysSubdomainShowsTheMainDomainsIcon() {
        let app = SharedApp.start(auth: "signed-in", gmail: "company-subdomain")
        let row = app.descendants(matching: .any)["inbox-row-t-fernway"]
        XCTAssertTrue(row.appears(within: 15), "The subdomain's mail didn't appear")
        let other = app.descendants(matching: .any)["inbox-row-t-fernway-orders"]
        XCTAssertTrue(other.appears(within: 5), "The other subdomain's mail didn't appear")
        for row in [row, other] {
            XCTAssertEqual(avatars("sender-domain-icon", in: row).count, 0, "The icon shows before any mail is opened")
        }
        attach(app, named: "domain-icon-subdomain-before")
        openAndGoBack("t-fernway", avatar: "sender-domain-icon", in: app)
        XCTAssertTrue(avatars("sender-domain-icon", in: row).firstMatch.appears(within: 10), "The row shows no icon")
        XCTAssertEqual(avatars("sender-avatar", in: row).count, 0)
        XCTAssertTrue(
            avatars("sender-domain-icon", in: other).firstMatch.appears(within: 10), "The unopened row shows no icon")
        attach(app, named: "domain-icon-subdomain-inbox")
    }

    /// The newsletter's sender is a contact with a photo, but Contacts was never asked: its row shows the company's icon
    /// once its mail is opened. Allowing Contacts puts the photo in the icon's place, in the inbox, in the thread and in a
    /// search (decisions 0106 and 0108).
    @MainActor
    func testAContactsPhotoReplacesTheirCompanysIcon() {
        let app = SharedApp.launch(auth: "signed-in", gmail: "fixture", arguments: ["--pillar-fake-contacts=not-asked-company"])
        defer { SharedApp.endLaunch() }
        let news = app.descendants(matching: .any)["inbox-row-t-news"]
        XCTAssertTrue(news.appears(within: 15), "The newsletter didn't appear")
        openAndGoBack("t-news", avatar: "sender-domain-icon", in: app)
        XCTAssertTrue(avatars("sender-domain-icon", in: news).firstMatch.appears(within: 10), "The row shows no icon")

        app.buttons["settings-button"].tap()
        let ask = app.buttons["show-contact-photos"]
        XCTAssertTrue(ask.appears(within: 5), "No Show contact photos row")
        ask.tap()
        XCTAssertTrue(ask.disappears(within: 5), "The row stayed once Contacts was allowed")
        app.buttons["settings-close"].tap()
        checkPhoto(in: news)
        XCTAssertEqual(avatars("sender-domain-icon", in: news).count, 0, "The icon stayed beside the photo")
        attach(app, named: "photo-over-icon-inbox")

        openAndGoBack("t-news", avatar: "sender-contact-photo", in: app)

        // The search shows only once the inbox has slid back in: as a field, or on some devices a button.
        let field = app.searchFields.firstMatch
        let search = app.buttons.matching(NSPredicate(format: "label == %@", "Search")).firstMatch
        XCTAssertTrue(eventually(within: 10) { field.exists || search.exists }, "No search in the inbox")
        if !field.exists { search.tap() }
        XCTAssertTrue(field.appears(within: 5), "No native search field")
        field.tap()
        field.typeText("hollow")
        let result = app.descendants(matching: .any)["search-row-t-news"]
        XCTAssertTrue(result.appears(within: 15), "The search found nothing")
        checkPhoto(in: result)
        XCTAssertEqual(avatars("sender-domain-icon", in: result).count, 0, "The icon shows in the search")
    }

    /// Opens a thread of one message, checks that its header comes to show `avatar` and only that, and goes back.
    @MainActor
    private func openAndGoBack(_ threadID: String, avatar id: String, in app: XCUIApplication) {
        app.descendants(matching: .any)["inbox-row-\(threadID)"].tap()
        let thread = app.descendants(matching: .any)["thread-\(threadID)"]
        XCTAssertTrue(thread.appears(within: 10), "\(threadID) didn't open")
        let avatar = avatars(id, in: thread).firstMatch
        XCTAssertTrue(avatar.appears(within: 10), "No \(id) in \(threadID)")
        XCTAssertEqual(avatar.frame.width, 40, accuracy: 0.5)
        let shown = ["sender-domain-icon", "sender-avatar", "sender-contact-photo"]
            .reduce(0) { $0 + avatars($1, in: thread).count }
        XCTAssertEqual(shown, 1, "More than one avatar in \(threadID)")
        attach(app, named: "domain-icon-\(threadID)")
        let back = app.buttons.matching(NSPredicate(format: "identifier == 'BackButton' OR label == 'Inbox'")).firstMatch
        XCTAssertTrue(back.appears(within: 5), "No back button")
        back.tap()
        XCTAssertTrue(app.descendants(matching: .any)["inbox-row-\(threadID)"].appears(within: 5))
    }

    /// Contacts never asked: the inbox shows initials until a tap on Settings' row asks, with the fake allowing. Then the
    /// row is gone and Bruno's photo shows in the inbox, in a thread beside Ada's initials, and in a search (decision 0108).
    @MainActor
    func testSettingsAsksForContactsAndTheirPhotosShow() {
        let app = SharedApp.launch(auth: "signed-in", gmail: "fixture", arguments: ["--pillar-fake-contacts=not-asked"])
        defer { SharedApp.endLaunch() }
        let lunch = app.descendants(matching: .any)["inbox-row-t-lunch"]
        XCTAssertTrue(lunch.appears(within: 15), "The fixture inbox didn't sync")
        XCTAssertEqual(avatars("sender-avatar", in: lunch).count, 1)
        XCTAssertEqual(avatars("sender-contact-photo", in: lunch).count, 0, "A photo shows before Contacts was asked for")

        app.buttons["settings-button"].tap()
        let ask = app.buttons["show-contact-photos"]
        XCTAssertTrue(ask.appears(within: 5), "No Show contact photos row")
        attach(app, named: "contact-photos-not-asked")
        ask.tap()
        XCTAssertTrue(ask.disappears(within: 5), "The row stayed once Contacts was allowed")
        XCTAssertFalse(app.descendants(matching: .any)["contact-photos-off"].exists)
        // The system's close button, an X, rather than a word (PILLAR-101).
        XCTAssertEqual(app.buttons["settings-close"].label, "Close")
        app.buttons["settings-close"].tap()

        checkPhoto(in: lunch)
        XCTAssertTrue(lunch.label.hasPrefix("Ada Fernsby, Bruno Quill"), "Got: \(lunch.label)")
        attach(app, named: "contact-photos-inbox")

        lunch.tap()
        let thread = app.descendants(matching: .any)["thread-t-lunch"]
        XCTAssertTrue(thread.appears(within: 10), "The thread didn't open")
        checkPhoto(in: thread, initials: 1)
        attach(app, named: "contact-photos-thread")
        let back = app.buttons.matching(NSPredicate(format: "identifier == 'BackButton' OR label == 'Inbox'")).firstMatch
        XCTAssertTrue(back.appears(within: 5), "No back button")
        back.tap()

        // The search shows only once the inbox has slid back in: as a field, or on some devices a button.
        let field = app.searchFields.firstMatch
        let search = app.buttons.matching(NSPredicate(format: "label == %@", "Search")).firstMatch
        XCTAssertTrue(eventually(within: 10) { field.exists || search.exists }, "No search in the inbox")
        if !field.exists { search.tap() }
        XCTAssertTrue(field.appears(within: 5), "No native search field")
        field.tap()
        field.typeText("lunch")
        let result = app.descendants(matching: .any)["search-row-t-lunch"]
        XCTAssertTrue(result.appears(within: 15), "The search found nothing")
        checkPhoto(in: result)
        attach(app, named: "contact-photos-search")
    }

    /// Denied: Settings says where to turn it on, with nothing to tap, and the inbox shows initials as before.
    @MainActor
    func testDeniedContactsAreExplainedInSettingsOnly() {
        let app = SharedApp.launch(auth: "signed-in", gmail: "fixture", arguments: ["--pillar-fake-contacts=not-asked-denies"])
        defer { SharedApp.endLaunch() }
        let lunch = app.descendants(matching: .any)["inbox-row-t-lunch"]
        XCTAssertTrue(lunch.appears(within: 15), "The fixture inbox didn't sync")
        app.buttons["settings-button"].tap()
        let ask = app.buttons["show-contact-photos"]
        XCTAssertTrue(ask.appears(within: 5), "No Show contact photos row")
        ask.tap()
        let off = app.descendants(matching: .any)["contact-photos-off"]
        XCTAssertTrue(off.appears(within: 5), "Settings doesn't say that contact photos are off")
        XCTAssertTrue(off.label.contains("iOS Settings"), "Got: \(off.label)")
        XCTAssertFalse(ask.exists, "The row still offers to ask")
        XCTAssertEqual(app.alerts.count, 0)
        attach(app, named: "contact-photos-denied")
        app.buttons["settings-close"].tap()
        XCTAssertTrue(off.disappears(within: 5))
        XCTAssertEqual(avatars("sender-avatar", in: lunch).count, 1)
        XCTAssertEqual(avatars("sender-contact-photo", in: lunch).count, 0)
    }

    /// Contacts allowed from compose's "Suggest from Contacts" row: photos show in the inbox once compose closes.
    @MainActor
    func testAllowingContactsInComposeShowsPhotosToo() {
        let app = SharedApp.launch(auth: "signed-in", gmail: "recipients", arguments: ["--pillar-fake-contacts=not-asked"])
        defer { SharedApp.endLaunch() }
        let lunch = app.descendants(matching: .any)["inbox-row-t-lunch"]
        XCTAssertTrue(lunch.appears(within: 15), "The recipients mail didn't sync")
        XCTAssertEqual(avatars("sender-contact-photo", in: lunch).count, 0)
        app.buttons["compose-button"].tap()
        let to = app.textFields["compose-to"]
        XCTAssertTrue(to.appears(within: 10), "The compose sheet didn't open")
        to.tap()
        to.typeText("may")
        let ask = app.buttons["compose-suggest-contacts"]
        XCTAssertTrue(ask.appears(within: 10), "No Suggest from Contacts row")
        ask.tap()
        XCTAssertTrue(ask.disappears(within: 5), "The row stayed once Contacts was allowed")
        app.buttons["compose-cancel"].tap()
        let discard = app.buttons["Discard Draft"]
        if discard.appears(within: 3) { discard.tap() }
        checkPhoto(in: lunch)
    }

    /// `element` comes to show one contact photo, 40 points across, beside this many initials.
    @MainActor
    private func checkPhoto(in element: XCUIElement, initials: Int = 0) {
        let photo = avatars("sender-contact-photo", in: element).firstMatch
        XCTAssertTrue(photo.appears(within: 10), "No contact photo")
        XCTAssertEqual(photo.frame.width, 40, accuracy: 0.5)
        XCTAssertEqual(avatars("sender-contact-photo", in: element).count, 1)
        XCTAssertEqual(avatars("sender-avatar", in: element).count, initials)
    }

    @MainActor
    private func avatars(_ id: String, in element: XCUIElement) -> XCUIElementQuery {
        element.descendants(matching: .any).matching(identifier: id)
    }

    /// The row holds one avatar, 40 points across, and is read without the avatar's initials.
    @MainActor
    private func checkAvatar(in rowID: String, of app: XCUIApplication) {
        let row = app.descendants(matching: .any)[rowID]
        XCTAssertTrue(row.appears(within: 15), "\(rowID) didn't appear")
        let avatars = row.descendants(matching: .any).matching(identifier: "sender-avatar")
        XCTAssertEqual(avatars.count, 1, "\(rowID) has no avatar")
        XCTAssertEqual(avatars.firstMatch.frame.width, 40, accuracy: 0.5)
        XCTAssertTrue(row.label.hasPrefix("Cleo Marsh"), "Got: \(row.label)")
        XCTAssertFalse(row.label.contains("CM"), "The row reads the avatar's initials: \(row.label)")
    }

    @MainActor
    private func attach(_ app: XCUIApplication, named name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
