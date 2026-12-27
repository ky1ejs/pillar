import XCTest

/// The sender's avatar in inbox rows, search results and threads, on the fake Gmail. XCTest lists the parts of a row
/// that accessibility reads as one element, so it finds the avatar by its identifier though VoiceOver doesn't;
/// `AvatarAccessibilityTests` checks what is read.
final class AvatarTests: XCTestCase {
    private static let photo = "sender-contact-photo"
    private static let icon = "sender-domain-icon"
    private static let initials = "sender-avatar"

    /// A thread of the `avatars` mailbox: what its row shows until its mail is opened and from then on, and what its
    /// messages show once open.
    private struct Conversation {
        let id: String
        let before: String
        let after: String
        let messages: [String]
    }

    /// The companies come last, so a request any other sender started would be on the list by the time theirs are.
    private static let conversations = [
        // Bruno, a contact with a photo, answered Ada, a contact without one.
        Conversation(id: "t-lunch", before: photo, after: photo, messages: [initials, photo]),
        Conversation(id: "t-alias", before: initials, after: initials, messages: [initials]),
        // Maya has a photo. The newest message is Sam's own, and he has none, so the row's photo is hers.
        Conversation(id: "t-picnic", before: photo, after: photo, messages: [photo, initials]),
        // No DMARC result, a failed one, and a pass from a shared mailbox.
        Conversation(id: "t-garden", before: initials, after: initials, messages: [initials]),
        Conversation(id: "t-receipt", before: initials, after: initials, messages: [initials]),
        Conversation(id: "t-shared", before: initials, after: initials, messages: [initials]),
        // Verified companies. The second writes from a subdomain, and shows its main domain's icon.
        Conversation(id: "t-news", before: initials, after: icon, messages: [icon]),
        Conversation(id: "t-fernway", before: initials, after: icon, messages: [icon]),
    ]

    /// Verified mail from the second company's other subdomain, which the walk never opens. It shows the company's icon
    /// once `t-fernway` has been opened (decision 0131).
    private static let neverOpened = Conversation(id: "t-fernway-orders", before: initials, after: icon, messages: [])

    override func setUp() {
        continueAfterFailure = false
    }

    /// Every kind of sender, through the inbox, a search, each thread and a relaunch, with the picture each avatar shows
    /// (decisions 0098, 0106, 0108 and 0131). The fake sites record every request: none until a company's verified mail
    /// is opened, then its main domain's, and its own only if that has no icon. Neither is asked again, in a second open or
    /// after a relaunch.
    @MainActor
    func testEverySenderShowsTheirPictureAndOnlyAnOpenedCompanyIsAsked() {
        let contacts = ["--pillar-fake-contacts=allowed"]
        var app = SharedApp.launch(auth: "signed-in", gmail: "avatars", arguments: contacts)
        defer { SharedApp.endLaunch() }
        let none = "icons="

        XCTAssertTrue(row("t-lunch", in: app).appears(within: 15), "The avatars mailbox didn't sync")
        for conversation in Self.conversations + [Self.neverOpened] {
            check(reveal(conversation.id, in: app), shows: [conversation.before], conversation.id)
        }
        reveal("t-lunch", in: app)
        attach(app, named: "walk-inbox-before")
        search(in: app, shows: ["t-lunch": Self.photo, "t-picnic": Self.photo, "t-alias": Self.initials,
                                "t-news": Self.initials, "t-fernway": Self.initials])
        XCTAssertEqual(iconRequests(in: app), none, "The inbox or the search asked for an icon")

        for conversation in Self.conversations {
            open(conversation, in: app)
            check(reveal(conversation.id, in: app), shows: [conversation.after], conversation.id)
            if conversation.after != Self.icon {
                XCTAssertEqual(iconRequests(in: app), none, "Opening \(conversation.id) asked for an icon")
            }
        }
        check(reveal(Self.neverOpened.id, in: app), shows: [Self.neverOpened.after], Self.neverOpened.id)
        for conversation in Self.conversations where conversation.after == Self.icon { open(conversation, in: app) }
        reveal("t-lunch", in: app)
        attach(app, named: "walk-inbox")
        search(in: app, shows: ["t-lunch": Self.photo, "t-picnic": Self.photo, "t-alias": Self.initials,
                                "t-news": Self.icon, "t-fernway": Self.icon])
        XCTAssertEqual(iconRequests(in: app), none + [
            "https://example.com/apple-touch-icon.png", "https://example.com/favicon.ico",
            "https://gazette.example.com/apple-touch-icon.png",
            "https://fernway.example/apple-touch-icon.png",
        ].joined(separator: " "))

        SharedApp.endLaunch()
        app = SharedApp.launch(auth: "signed-in", gmail: "avatars", keepStore: true, arguments: contacts)
        XCTAssertTrue(row("t-lunch", in: app).appears(within: 15), "The kept mail didn't show")
        for conversation in Self.conversations + [Self.neverOpened] {
            check(reveal(conversation.id, in: app), shows: [conversation.after], "\(conversation.id), relaunched")
        }
        // Another thread last, so a request from the companies' would be on the list by then.
        for conversation in Self.conversations.reversed().prefix(3) { open(conversation, in: app) }
        XCTAssertEqual(iconRequests(in: app), none, "The relaunched app asked again")
    }

    /// Contacts denied, no icon kept and every site out of reach, then Gmail too: initials as soon as a row or a message
    /// is there, and no error but the inbox's own note once Gmail can't be reached.
    @MainActor
    func testWithNoContactsAndNoNetworkEveryAvatarShowsInitials() {
        var app = SharedApp.launch(auth: "signed-in", gmail: "avatars", arguments: [
            "--pillar-fake-contacts=denied", "--pillar-fake-icons=unreachable",
        ])
        defer { SharedApp.endLaunch() }
        XCTAssertTrue(row("t-lunch", in: app).appears(within: 15), "The avatars mailbox didn't sync")

        for gmailIsReachable in [true, false] {
            if !gmailIsReachable {
                app = SharedApp.start(auth: "offline", gmail: "offline", keepStore: true)
                XCTAssertTrue(row("t-lunch", in: app).appears(within: 15), "The kept mail didn't show")
            }
            for conversation in Self.conversations + [Self.neverOpened] {
                check(reveal(conversation.id, in: app), shows: [Self.initials], conversation.id, atOnce: true)
            }
            attach(app, named: "no-contacts-no-network-\(gmailIsReachable ? "gmail" : "offline")")
            for conversation in Self.conversations.reversed().prefix(2) {
                open(Conversation(id: conversation.id, before: Self.initials, after: Self.initials,
                                  messages: [Self.initials]), in: app, atOnce: true)
            }
            XCTAssertEqual(app.alerts.count, 0)
            let note = app.descendants(matching: .any)["inbox-sync-error"]
            if gmailIsReachable {
                XCTAssertTrue(iconRequests(in: app).contains("https://example.com/"), "No site was tried")
                XCTAssertFalse(note.exists, "Got: \(note.label)")
            }
        }
    }

    @MainActor
    private func row(_ threadID: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)["inbox-row-\(threadID)"]
    }

    /// The thread's row, once the inbox is scrolled to where its top can be tapped: a row partly under the navigation
    /// bar counts as hittable too, but the bar takes taps there.
    @MainActor @discardableResult
    private func reveal(_ threadID: String, in app: XCUIApplication) -> XCUIElement {
        let row = row(threadID, in: app)
        let bar = app.navigationBars.firstMatch
        func isUnderBar() -> Bool { row.exists && row.frame.minY < bar.frame.maxY }
        for goesDown in [true, true, false, false, false] {
            if row.exists, row.isHittable, !isUnderBar() { break }
            if goesDown && !isUnderBar() { app.swipeUp(velocity: .slow) } else { app.swipeDown(velocity: .slow) }
            // The inbox ignores a tap while it still scrolls.
            var last = CGRect.null, repeats = 0
            _ = eventually(within: 5) {
                let now = app.descendants(matching: .any).matching(
                    NSPredicate(format: "identifier BEGINSWITH 'inbox-row-'")).firstMatch.frame
                repeats = now == last ? repeats + 1 : 0
                last = now
                return repeats >= 3
            }
        }
        XCTAssertTrue(row.holds(NSPredicate(format: "hittable == true"), within: 5) && !isUnderBar(),
                      "\(threadID) can't be tapped in the inbox. \(onScreen(in: app))")
        return row
    }

    /// `element` comes to show these pictures and no other, each 40 points across; or shows them already, `atOnce`.
    @MainActor
    private func check(
        _ element: XCUIElement, shows pictures: [String], _ what: String, atOnce: Bool = false
    ) {
        func shown() -> [String: Int] {
            Dictionary(uniqueKeysWithValues: [Self.photo, Self.icon, Self.initials].map {
                ($0, avatars($0, in: element).count)
            }).filter { $0.value > 0 }
        }
        let expected = Dictionary(grouping: pictures) { $0 }.mapValues(\.count)
        XCTAssertTrue(eventually(within: atOnce ? 0 : 10) { shown() == expected }, "\(what) shows \(shown()), not \(expected)")
        for picture in expected.keys {
            XCTAssertEqual(avatars(picture, in: element).firstMatch.frame.width, 40, accuracy: 0.5, what)
        }
    }

    /// The bars, alerts, rows and threads on screen, with their frames, for a failure's message: CI keeps no screenshot.
    @MainActor
    private func onScreen(in app: XCUIApplication) -> String {
        let shown = app.descendants(matching: .any).matching(NSPredicate(
            format: "elementType IN %@ OR identifier BEGINSWITH 'inbox-row-' OR identifier BEGINSWITH 'thread-'",
            [XCUIElement.ElementType.navigationBar.rawValue, XCUIElement.ElementType.alert.rawValue]))
        return "On screen: " + shown.allElementsBoundByIndex.map { "\($0.identifier) \($0.frame)" }.joined(separator: ", ")
    }

    /// Opens the thread, checks its messages' pictures and goes back.
    @MainActor
    private func open(_ conversation: Conversation, in app: XCUIApplication, atOnce: Bool = false) {
        // Near its top, since the search bar takes taps over the lower part of the last row.
        let row = reveal(conversation.id, in: app), frame = row.frame
        let point = row.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.2)), tapped = point.screenPoint
        point.tap()
        let thread = app.descendants(matching: .any)["thread-\(conversation.id)"]
        XCTAssertTrue(thread.appears(within: 10),
                      "\(conversation.id) didn't open. Tapped \(tapped), its row at \(frame). \(onScreen(in: app))")
        check(thread, shows: conversation.messages, "\(conversation.id), open", atOnce: atOnce)
        attach(app, named: "walk-\(conversation.id)")
        let back = app.buttons.matching(NSPredicate(format: "identifier == 'BackButton' OR label == 'Inbox'")).firstMatch
        XCTAssertTrue(back.appears(within: 5), "No back button")
        back.tap()
        XCTAssertTrue(row.appears(within: 5), "The inbox didn't come back")
    }

    /// Searches for a word several of the mails hold, checks these results' pictures, and closes the search.
    @MainActor
    private func search(in app: XCUIApplication, shows pictures: [String: String]) {
        let field = app.searchFields.firstMatch
        let search = app.buttons.matching(NSPredicate(format: "label == %@", "Search")).firstMatch
        XCTAssertTrue(eventually(within: 10) { field.exists || search.exists }, "No search in the inbox")
        if search.exists { search.tap() } else { field.tap() }
        XCTAssertTrue(field.appears(within: 5), "No native search field")
        XCTAssertTrue(app.keyboards.firstMatch.appears(within: 5), "Search didn't open the keyboard")
        field.typeText("the")
        for (id, picture) in pictures {
            let result = app.descendants(matching: .any)["search-row-\(id)"]
            XCTAssertTrue(result.appears(within: 15), "The search didn't find \(id)")
            check(result, shows: [picture], "\(id), found")
        }
        attach(app, named: "walk-search")
        let close = app.buttons["close"]
        XCTAssertTrue(close.holds(NSPredicate(format: "hittable == true"), within: 5), "No search close button")
        close.tap()
        XCTAssertTrue(close.disappears(within: 5))
        XCTAssertTrue(app.keyboards.firstMatch.disappears(within: 5))
    }

    /// The URLs the app asked for an icon since its launch, as `FakeIconRequestsLabel` lists them, once the list has
    /// stood still for a second: it is read four times in that.
    @MainActor
    private func iconRequests(in app: XCUIApplication) -> String {
        let label = app.descendants(matching: .any)["fake-icon-requests"]
        var last = label.label, since = Date()
        _ = eventually(within: 10) {
            let now = label.label
            if now != last { (last, since) = (now, Date()) }
            return Date().timeIntervalSince(since) >= 1
        }
        return last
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

    @MainActor
    private func attach(_ app: XCUIApplication, named name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
