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
