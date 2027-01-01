import UIKit
import XCTest

/// The inbox and thread views on the fake Google client, the fake mail service and the fake Gmail
/// (AppEnvironment's launch arguments, FakeGmailServer's modes). Nothing here reaches Google, Gmail or the service.
/// Each test starts from its own scenario in one shared launch (`SharedApp`), which sets the fake Gmail and empties
/// the store, or keeps it as a relaunch with `--pillar-keep-store` would. Only the cold launch's timing takes a launch
/// of its own. Identifiers are kept in step with the ones the unit tests pin.
final class InboxTests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    /// The app on these fakes, as a fresh launch on them would start.
    @MainActor
    private func start(auth: String, gmail: String, keepStore: Bool = false) -> XCUIApplication {
        SharedApp.start(auth: auth, gmail: gmail, keepStore: keepStore)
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

    /// The goal's Done-when check: sign in, sync, see a fixture thread, open it and read its body.
    @MainActor
    func testSignInSyncsAndOpensAFixtureThread() {
        let app = start(auth: "signed-out", gmail: "fixture")
        let signIn = app.buttons["sign-in-button"]
        XCTAssertTrue(signIn.appears(within: 10))
        signIn.tap()

        let row = element(app, "inbox-row-t-lunch")
        XCTAssertTrue(row.appears(within: 15), "The fixture thread didn't reach the inbox")
        XCTAssertTrue(row.label.contains("Lunch on Friday"), "Got: \(row.label)")
        XCTAssertTrue(row.label.contains("Ada Fernsby, Bruno Quill"), "Got: \(row.label)")
        screenshot(app, "inbox")
        row.tap()

        XCTAssertTrue(element(app, "thread-t-lunch").appears(within: 10), "The thread didn't open")
        let first = element(app, "message-body-m-lunch-1")
        XCTAssertTrue(first.appears(within: 10))
        XCTAssertTrue(first.label.contains("The new place on Elm Street opens at noon."), "Got: \(first.label)")
        // The reply is in the same thread (FR-20); its body is HTML, in a web view.
        let reply = app.webViews["message-body-m-lunch-2"]
        XCTAssertTrue(reply.appears(within: 10), "The reply's HTML isn't in a web view")
        XCTAssertTrue(text(in: reply, containing: "book a table for").appears(within: 10), "The reply's text is missing")
        screenshot(app, "thread")
    }

    /// PILLAR-252: a web address in a plain text mail is a link, and a tap on it leaves for the browser.
    @MainActor
    func testALinkInAPlainTextMailOpensTheBrowser() {
        let app = start(auth: "signed-in", gmail: "odd-mail")
        let row = element(app, "inbox-row-t-odd-20")
        XCTAssertTrue(row.appears(within: 15), "The plain text mail didn't reach the inbox")
        row.tap()
        let link = app.links["https://tasks.example.com/hollow-lane/HOLLOW-7"]
        XCTAssertTrue(link.appears(within: 10), "The address isn't a link: \(app.debugDescription)")
        screenshot(app, "plain-text-link")
        link.tap()
        let safari = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
        XCTAssertTrue(safari.wait(for: .runningForeground, timeout: 15), "The link didn't open the browser")
        safari.terminate()
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
    }

    /// A long plain text mail gets its links too, which are looked for off the main thread.
    @MainActor
    func testALongPlainTextMailHasItsLinks() {
        let app = start(auth: "signed-in", gmail: "odd-mail")
        let row = element(app, "inbox-row-t-odd-21")
        XCTAssertTrue(row.appears(within: 15), "The long plain text mail didn't reach the inbox")
        row.tap()
        let link = app.links["https://tasks.example.com/hollow-lane/notes"]
        XCTAssertTrue(link.appears(within: 10), "The address isn't a link")
    }

    @MainActor
    func testArchiveFromThreadDetail() {
        let app = start(auth: "signed-in", gmail: "fixture")
        let row = element(app, "inbox-row-t-lunch")
        XCTAssertTrue(row.appears(within: 15))
        row.tap()

        let archive = app.buttons["thread-archive"]
        XCTAssertTrue(archive.appears(within: 10))
        screenshot(app, "archive-action")
        archive.tap()

        XCTAssertTrue(element(app, "thread-t-lunch").disappears(within: 10))
        XCTAssertTrue(element(app, "thread-t-alias").holds(NSPredicate(format: "hittable == true"), within: 10),
                      "Archive didn't show the thread below")
        backToInbox(app)
        XCTAssertTrue(row.disappears(within: 10))
        XCTAssertTrue(element(app, "inbox-row-t-news").exists)
        screenshot(app, "archive-inbox")
    }

    /// A real gesture (decision 0133).
    @MainActor
    func testSwipingMovesBetweenThreads() {
        let app = start(auth: "signed-in", gmail: "fixture")
        let row = element(app, "inbox-row-t-lunch")
        XCTAssertTrue(row.appears(within: 15))
        row.tap()
        let lunch = element(app, "thread-t-lunch")
        XCTAssertTrue(lunch.appears(within: 10))

        lunch.swipeLeft()
        let next = element(app, "thread-t-alias")
        // A page off screen is still in the tree, so these check that it can be touched.
        let onScreen = NSPredicate(format: "hittable == true")
        XCTAssertTrue(next.holds(onScreen, within: 10), "A swipe left didn't show the thread below")
        next.swipeRight()
        XCTAssertTrue(lunch.holds(onScreen, within: 10), "A swipe right didn't go back to the thread above")

        // After swiping, Archive still shows the very next thread, and doesn't skip past it.
        app.buttons["thread-archive"].tap()
        XCTAssertTrue(lunch.disappears(within: 10))
        XCTAssertTrue(next.holds(onScreen, within: 10), "Archive didn't show the thread below")
    }

    /// The system's snooze sheet. The thread leaves the inbox under the pager, which must stay on it.
    @MainActor
    func testSnoozingTheOpenThreadKeepsItOnScreen() {
        let app = start(auth: "signed-in", gmail: "fixture")
        let row = element(app, "inbox-row-t-alias")
        XCTAssertTrue(row.appears(within: 15))
        row.tap()
        let more = app.buttons["thread-more-actions"]
        XCTAssertTrue(more.appears(within: 10))
        more.tap()
        app.buttons["thread-snooze"].tap()
        app.buttons["snooze-one-hour"].tap()
        let save = app.buttons["snooze-save"]
        save.tap()
        XCTAssertTrue(save.disappears(within: 10))
        // Archive goes once the thread is out of the inbox.
        XCTAssertTrue(app.buttons["thread-archive"].disappears(within: 10))
        XCTAssertTrue(element(app, "thread-t-alias").holds(NSPredicate(format: "hittable == true"), within: 10),
                      "The pager moved off the snoozed thread")
    }

    /// A real gesture (decision 0133).
    @MainActor
    func testAShortSlowDragStaysOnTheFirstThread() {
        let app = start(auth: "signed-in", gmail: "fixture")
        let row = element(app, "inbox-row-t-lunch")
        XCTAssertTrue(row.appears(within: 15))
        row.tap()
        let lunch = element(app, "thread-t-lunch")
        XCTAssertTrue(lunch.appears(within: 10))

        let from = lunch.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.5))
        let to = lunch.coordinate(withNormalizedOffset: CGVector(dx: 0.55, dy: 0.5))
        from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.3)

        XCTAssertFalse(lunch.disappears(within: 3), "A short drag left the thread")
        XCTAssertTrue(lunch.isHittable)
    }

    /// A real gesture (decision 0133).
    @MainActor
    func testSwipingRightOnTheFirstThreadGoesBack() {
        let app = start(auth: "signed-in", gmail: "fixture")
        let row = element(app, "inbox-row-t-lunch")
        XCTAssertTrue(row.appears(within: 15))
        row.tap()
        let lunch = element(app, "thread-t-lunch")
        XCTAssertTrue(lunch.appears(within: 10))

        lunch.swipeRight()

        XCTAssertTrue(lunch.disappears(within: 10), "A swipe right didn't leave the first thread")
        XCTAssertTrue(row.holds(NSPredicate(format: "hittable == true"), within: 10))
    }

    @MainActor
    func testTrashFromThreadDetail() {
        let app = start(auth: "signed-in", gmail: "fixture")
        let row = element(app, "inbox-row-t-lunch")
        XCTAssertTrue(row.appears(within: 15))
        row.tap()

        let trash = app.buttons["thread-trash"]
        XCTAssertTrue(trash.appears(within: 10))
        screenshot(app, "thread-actions")
        trash.tap()

        XCTAssertTrue(element(app, "thread-t-lunch").disappears(within: 10))
        backToInbox(app)
        XCTAssertTrue(row.disappears(within: 10))
        XCTAssertTrue(element(app, "inbox-row-t-news").exists)
    }

    @MainActor
    func testParkedArchiveCanBeRetriedFromTheInbox() {
        let app = start(auth: "signed-in", gmail: "archive-refused-once")
        let row = element(app, "inbox-row-t-lunch")
        XCTAssertTrue(row.appears(within: 15))
        row.tap()

        let archive = app.buttons["thread-archive"]
        XCTAssertTrue(archive.appears(within: 10))
        archive.tap()
        XCTAssertTrue(element(app, "thread-t-lunch").disappears(within: 10))
        backToInbox(app)

        let retry = app.buttons["Retry Mailbox Edits"]
        XCTAssertTrue(retry.appears(within: 10))
        XCTAssertTrue(app.staticTexts["Some mailbox edits couldn’t be synced"].exists)
        XCTAssertFalse(row.exists)
        XCTAssertTrue(element(app, "inbox-row-t-news").exists)
        screenshot(app, "archive-recovery")
        let arrival = element(app, "inbox-row-t-new")
        XCTAssertFalse(arrival.exists)
        retry.tap()

        // Gmail exposes this history record only once it has accepted the archive.
        XCTAssertTrue(arrival.appears(within: 10))
        XCTAssertTrue(retry.disappears(within: 10))
        XCTAssertFalse(row.exists)
    }

    /// Both directions remove the intended row before the fake Gmail server answers any request.
    @MainActor
    func testSuccessiveSwipesUpdateTheInboxWithGmailStillHeld() throws {
        let first = start(auth: "signed-in", gmail: "fixture")
        XCTAssertTrue(element(first, "inbox-row-t-lunch").appears(within: 15))
        let app = start(auth: "signed-in", gmail: "held", keepStore: true)
        XCTAssertTrue(element(app, "splash-view").disappears(within: 10))

        for (id, right) in [("t-lunch", true), ("t-news", false), ("t-alias", true), ("t-garden", false)] {
            let row = element(app, "inbox-row-\(id)")
            XCTAssertTrue(row.exists, "A previous swipe removed \(id)")
            let target = try swipeTarget(for: row, in: app)
            // 31% exceeds the normal threshold. The same 28% drag only commits at fast speed.
            let isFast = id == "t-alias" || id == "t-garden"
            let left: CGFloat = isFast ? 0.36 : 0.345
            let start = target.coordinate(withNormalizedOffset: CGVector(dx: right ? left : 1 - left, dy: 0.5))
            let end = target.coordinate(withNormalizedOffset: CGVector(dx: right ? 1 - left : left, dy: 0.5))
            if isFast {
                start.press(forDuration: 0, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.25)
                XCTAssertTrue(row.exists, "Slow 28% swipe removed \(id)")
                XCTAssertFalse(element(app, "thread-\(id)").exists)
                screenshot(app, "inbox-short-slow-\(right ? "archive" : "trash")")
            }
            // XCTest's .fast peaks near 320 pt/s on this short drag and eases off before
            // reaching the 26% floor. Give the sampled speed margin over 280 pt/s.
            let velocity = isFast ? XCUIGestureVelocity(rawValue: 1_500) : .slow
            start.press(forDuration: 0, thenDragTo: end, withVelocity: velocity,
                        thenHoldForDuration: isFast ? 0.25 : 0)
            XCTAssertTrue(row.disappears(within: 5), "First swipe did not remove \(id)")
            XCTAssertFalse(element(app, "thread-\(id)").exists, "The swipe opened \(id)")
            screenshot(app, "inbox-\(isFast ? "fast" : "slow")-\(right ? "archive" : "trash")")
        }
    }

    /// A dedicated fixture launch keeps animations enabled, so the list's animated layout path is exercised.
    @MainActor
    func testAnimatedSwipesCloseTheGapInBothDirections() async throws {
        SharedApp.endLaunch()
        let app = XCUIApplication()
        app.launchArguments = [
            "--pillar-fake-auth=signed-in", "--pillar-fake-service=ok", "--pillar-fake-gmail=fixture",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityM",
        ]
        app.launch()
        defer { app.terminate() }
        XCTAssertTrue(element(app, "splash-view").disappears(within: 10))

        for (id, nextID, right) in [("t-lunch", "t-alias", true), ("t-alias", "t-news", false)] {
            let row = element(app, "inbox-row-\(id)")
            let next = element(app, "inbox-row-\(nextID)")
            XCTAssertTrue(row.appears(within: 10))
            XCTAssertTrue(next.exists)
            let originalTop = row.frame.minY
            let start = row.coordinate(withNormalizedOffset: CGVector(dx: right ? 0.2 : 0.8, dy: 0.5))
            let end = row.coordinate(withNormalizedOffset: CGVector(dx: right ? 0.8 : 0.2, dy: 0.5))
            start.press(forDuration: 0.2, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.3)
            XCTAssertTrue(row.disappears(within: 5))
            XCTAssertTrue(eventually(within: 5) { next.exists && abs(next.frame.minY - originalTop) < 3 },
                          "The following row didn't close the gap")
            // XCTest exposes final accessibility frames before the animation finishes rendering.
            try await Task.sleep(for: .milliseconds(400))
        }
    }

    @MainActor
    func testASecondSwipeCanStayHeldWhileTheFirstRowIsRemoved() {
        SharedApp.endLaunch()
        let app = XCUIApplication()
        app.launchArguments = [
            "--pillar-fake-auth=signed-in", "--pillar-fake-service=ok", "--pillar-fake-gmail=fixture",
            "--pillar-test-overlapping-swipes",
        ]
        app.launch()
        defer { app.terminate() }
        XCTAssertTrue(element(app, "splash-view").disappears(within: 10))
        let first = element(app, "inbox-row-t-lunch")
        let second = element(app, "inbox-row-t-alias")
        XCTAssertTrue(first.exists)
        XCTAssertTrue(second.exists)

        // Resolve the screen locations before committing the first swipe. The second
        // finger starts on the old second slot, then holds through the first removal.
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let secondFrame = second.frame
        let secondStart = origin.withOffset(CGVector(dx: secondFrame.minX + 0.8 * secondFrame.width, dy: secondFrame.midY))
        let secondEnd = origin.withOffset(CGVector(dx: secondFrame.minX + 0.2 * secondFrame.width, dy: secondFrame.midY))
        swipe(first, right: true)
        secondStart.press(forDuration: 0.7, thenDragTo: secondEnd, withVelocity: .fast, thenHoldForDuration: 0)

        let transitions = element(app, "root-view").value as? String ?? ""
        XCTAssertTrue(transitions.contains(";removed=t-lunch;holding=t-alias"), transitions)
        XCTAssertTrue(first.disappears(within: 5))
        XCTAssertTrue(second.disappears(within: 5))
        XCTAssertFalse(element(app, "thread-t-alias").exists)

        let third = element(app, "inbox-row-t-news")
        let fourth = element(app, "inbox-row-t-garden")
        XCTAssertTrue(third.exists)
        XCTAssertTrue(fourth.exists)
        swipe(third, right: true)
        swipe(fourth, right: false)
        let rapid = element(app, "root-view").value as? String ?? ""
        XCTAssertTrue(rapid.contains(";committed=t-garden;departing=t-news"), rapid)
        XCTAssertTrue(third.disappears(within: 5))
        XCTAssertTrue(fourth.disappears(within: 5))
        XCTAssertTrue(element(app, "inbox-row-t-receipt").exists)
    }

    @MainActor
    func testPartialSwipesInBothDirectionsLeaveTheCachedInboxIntact() throws {
        let first = start(auth: "signed-in", gmail: "fixture")
        XCTAssertTrue(element(first, "inbox-row-t-lunch").appears(within: 15))
        let app = start(auth: "signed-in", gmail: "held", keepStore: true)
        XCTAssertTrue(element(app, "splash-view").disappears(within: 10))
        let row = element(app, "inbox-row-t-lunch")
        let target = try swipeTarget(for: row, in: app)
        let left = target.coordinate(withNormalizedOffset: CGVector(dx: 0.38, dy: 0.5))
        let right = target.coordinate(withNormalizedOffset: CGVector(dx: 0.62, dy: 0.5))

        for velocity in [XCUIGestureVelocity.slow, .fast] {
            left.press(forDuration: 0, thenDragTo: right, withVelocity: velocity, thenHoldForDuration: 0)
            XCTAssertTrue(row.exists, "A short right swipe removed the row")
            XCTAssertFalse(element(app, "thread-t-lunch").exists)
            right.press(forDuration: 0, thenDragTo: left, withVelocity: velocity, thenHoldForDuration: 0)
            XCTAssertTrue(row.exists, "A short left swipe removed the row")
            XCTAssertFalse(element(app, "thread-t-lunch").exists)
        }

        let reopened = start(auth: "signed-in", gmail: "held", keepStore: true)
        XCTAssertTrue(element(reopened, "inbox-row-t-lunch").appears(within: 10),
                      "A partial swipe changed the persisted inbox")
    }

    @MainActor
    func testInboxSwipesRequestLightImpactInBothDirections() throws {
        SharedApp.endLaunch()
        let app = XCUIApplication()
        app.launchArguments = [
            "--pillar-fake-auth=signed-in", "--pillar-fake-service=ok", "--pillar-fake-gmail=fixture",
            "--pillar-record-inbox-swipe-feedback",
        ]
        app.launch()
        defer { app.terminate() }
        XCTAssertTrue(element(app, "splash-view").disappears(within: 10))
        let list = element(app, "root-view")
        let lunch = element(app, "inbox-row-t-lunch")
        XCTAssertTrue(lunch.appears(within: 15))

        func assertRequests(_ styles: [UIImpactFeedbackGenerator.FeedbackStyle],
                            file: StaticString = #filePath, line: UInt = #line) {
            let expected = styles.map { String($0.rawValue) }.joined(separator: ",")
            let value = list.value as? String ?? ""
            XCTAssertTrue(value.hasSuffix(";swipe-feedback=[\(expected)]"), value, file: file, line: line)
        }

        assertRequests([])
        let target = try swipeTarget(for: lunch, in: app)
        let left = target.coordinate(withNormalizedOffset: CGVector(dx: 0.38, dy: 0.5))
        let right = target.coordinate(withNormalizedOffset: CGVector(dx: 0.62, dy: 0.5))
        left.press(forDuration: 0, thenDragTo: right, withVelocity: .slow, thenHoldForDuration: 0)
        right.press(forDuration: 0, thenDragTo: left, withVelocity: .slow, thenHoldForDuration: 0)
        XCTAssertTrue(lunch.exists)
        assertRequests([])

        let select = app.buttons["inbox-select"]
        select.tap()
        XCTAssertEqual(select.label, "Done")
        // A swipe of sufficient length is rejected while selecting threads.
        swipe(lunch, right: true)
        swipe(lunch, right: false)
        XCTAssertTrue(lunch.exists)
        assertRequests([])
        select.tap()

        swipe(lunch, right: true, velocity: .slow)
        XCTAssertTrue(lunch.disappears(within: 5))
        assertRequests([.light])

        let news = element(app, "inbox-row-t-news")
        XCTAssertTrue(news.exists)
        swipe(news, right: false, velocity: .slow)
        XCTAssertTrue(news.disappears(within: 5))
        assertRequests([.light, .light])
    }

    @MainActor
    func testHorizontalSwipePausesVerticalPanUntilRelease() throws {
        SharedApp.endLaunch()
        let app = XCUIApplication()
        app.launchArguments = [
            "--pillar-fake-auth=signed-in", "--pillar-fake-service=ok", "--pillar-fake-gmail=scrolling",
            "--pillar-test-scroll-pan",
        ]
        app.launch()
        defer { app.terminate() }
        let list = element(app, "root-view")
        let first = element(app, "inbox-row-t-scroll-1")
        XCTAssertTrue(first.appears(within: 15))
        XCTAssertTrue(element(app, "splash-view").disappears(within: 10))
        let lower = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.76))
        let upper = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.34))
        lower.press(forDuration: 0, thenDragTo: upper, withVelocity: .slow, thenHoldForDuration: 0.4)
        XCTAssertTrue(eventually(within: 5) { !first.exists || first.frame.maxY < list.frame.minY })

        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'inbox-row-t-scroll-'"))
        let center = list.frame.midY
        let visibleRow = try XCTUnwrap(rows.allElementsBoundByIndex.first { abs($0.frame.midY - center) < 40 })
        let row = element(app, visibleRow.identifier)
        let target = try swipeTarget(for: row, in: app)
        let bounds = target.frame
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let start = origin.withOffset(CGVector(dx: bounds.minX + bounds.width * 0.3, dy: bounds.midY))
        let drift = start.withOffset(CGVector(dx: bounds.width * 0.28, dy: -bounds.width * 0.196))
        let top = row.frame.minY
        start.press(forDuration: 0, thenDragTo: drift, withVelocity: .slow, thenHoldForDuration: 0.15)
        XCTAssertTrue(row.exists, "The short swipe should cancel on release")
        XCTAssertEqual(row.frame.minY, top, accuracy: 1, "Vertical drift should leave the list in place")
        let trace = try XCTUnwrap((list.value as? String)?.components(separatedBy: ";scroll-pan=")
            .dropFirst().last)
        let fields = trace.split(separator: ",")
        XCTAssertEqual(fields.count, 3, trace)
        XCTAssertGreaterThan(try XCTUnwrap(Int(fields[0])), 1, "Expected multiple in-flight samples")
        XCTAssertEqual(try XCTUnwrap(Int(fields[1])), 0, "The native pan was enabled during the swipe")
        XCTAssertLessThanOrEqual(try XCTUnwrap(Double(fields[2])), 1, "The list moved during the swipe")
        let motion = XCTAttachment(string: "Move samples: \(fields[0]), pan enabled: \(fields[1]), maximum drift: \(fields[2]) pt")
        motion.name = "inbox-horizontal-drift"
        motion.lifetime = .keepAlways
        add(motion)
        screenshot(app, "inbox-after-horizontal-drift")

        let vertical = start.withOffset(CGVector(dx: bounds.width * 0.12, dy: -bounds.width * 0.38))
        start.press(forDuration: 0, thenDragTo: vertical, withVelocity: .slow, thenHoldForDuration: 0.15)
        XCTAssertTrue(eventually(within: 5) { !row.exists || row.frame.minY < top - 20 },
                      "A vertical-first drag should scroll after the cancelled swipe")
        screenshot(app, "inbox-after-vertical-scroll")
    }

    @MainActor
    func testDiagonalSwipesInEitherDirection() throws {
        SharedApp.endLaunch()
        let app = XCUIApplication()
        app.launchArguments = [
            "--pillar-fake-auth=signed-in", "--pillar-fake-service=ok", "--pillar-fake-gmail=scrolling",
            "--pillar-test-scroll-pan",
        ]
        app.launch()
        defer { app.terminate() }
        let list = element(app, "root-view")
        let first = element(app, "inbox-row-t-scroll-1")
        XCTAssertTrue(first.appears(within: 15))
        XCTAssertTrue(element(app, "splash-view").disappears(within: 10))

        let lower = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.76))
        let upper = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.34))
        lower.press(forDuration: 0, thenDragTo: upper, withVelocity: .slow, thenHoldForDuration: 0.4)
        XCTAssertTrue(eventually(within: 5) { !first.exists || first.frame.maxY < list.frame.minY })

        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'inbox-row-t-scroll-'"))
        for (horizontal, vertical): (CGFloat, CGFloat) in [(1, -1), (-1, -1), (1, 1), (-1, 1)] {
            let center = list.frame.midY
            let visibleRow = try XCTUnwrap(rows.allElementsBoundByIndex.first { abs($0.frame.midY - center) < 40 })
            let row = element(app, visibleRow.identifier)
            let bounds = try swipeTarget(for: row, in: app).frame
            let start = app.coordinate(withNormalizedOffset: .zero).withOffset(
                CGVector(dx: bounds.midX - horizontal * bounds.width / 4, dy: bounds.midY))
            let end = start.withOffset(
                CGVector(dx: horizontal * bounds.width * 0.44, dy: vertical * bounds.width * 0.3692))
            start.press(forDuration: 0, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.15)
            let trace = try XCTUnwrap((list.value as? String)?.components(separatedBy: ";scroll-pan=").dropFirst().last,
                                      "The diagonal drag never claimed the list pan")
            let fields = trace.split(separator: ",")
            XCTAssertEqual(fields.count, 3, trace)
            XCTAssertGreaterThan(try XCTUnwrap(Int(fields[0])), 1, "The row lost the touch after pausing the pan")
            XCTAssertEqual(try XCTUnwrap(Int(fields[1])), 0, "The list pan remained enabled")
            XCTAssertLessThanOrEqual(try XCTUnwrap(Double(fields[2])), 1, "The list moved while the swipe was locked")
            XCTAssertTrue(row.disappears(within: 5), "The diagonal swipe did not remove its row")
        }
        screenshot(app, "inbox-after-diagonal-swipes")
    }

    @MainActor
    func testSwipeKeepsItsThreadWhenHistoryInsertsAndReordersRows() {
        let first = start(auth: "signed-in", gmail: "fixture")
        XCTAssertTrue(element(first, "inbox-row-t-lunch").appears(within: 15))
        let app = start(auth: "signed-in", gmail: "reordering-held", keepStore: true)
        XCTAssertTrue(element(app, "splash-view").disappears(within: 10))
        let lunch = element(app, "inbox-row-t-lunch")
        XCTAssertTrue(lunch.appears(within: 10))
        XCTAssertFalse(element(app, "inbox-row-t-new").exists)

        // Touch-down releases the history. The pause lets the store publish the new order before the drag.
        swipe(lunch, right: false, pressing: 5)
        XCTAssertTrue(lunch.disappears(within: 5))
        XCTAssertFalse(element(app, "thread-t-lunch").exists)
        XCTAssertTrue(element(app, "inbox-row-t-new").exists)
        let release = element(app, "root-view").value as? String ?? ""
        XCTAssertTrue(release.contains(";release-order=t-alias,t-new,t-lunch,"),
                      "The updated order wasn't observed before finger-up: \(release)")
        let fair = element(app, "inbox-row-t-alias")
        fair.tap()
        XCTAssertTrue(element(app, "thread-t-alias").appears(within: 5), "The next tap did not open the moved row")
    }

    @MainActor
    func testTrashSwipePreservesTheReplyThatArrivesWhileTheRowIsHeld() {
        let first = start(auth: "signed-in", gmail: "fixture")
        XCTAssertTrue(element(first, "inbox-row-t-alias").appears(within: 15))
        let app = start(auth: "signed-in", gmail: "reordering-held", keepStore: true)
        XCTAssertTrue(element(app, "splash-view").disappears(within: 10))
        let fair = element(app, "inbox-row-t-alias")
        XCTAssertTrue(fair.appears(within: 10))
        XCTAssertFalse(element(app, "inbox-row-t-new").exists)

        // History adds a reply to this very row before finger-up, while the older snapshot is still shown.
        swipe(fair, right: false, pressing: 5)
        let release = element(app, "root-view").value as? String ?? ""
        XCTAssertTrue(release.contains(";release-order=t-alias,t-new,t-lunch,"),
                      "The reply wasn't observed before finger-up: \(release)")
        XCTAssertTrue(fair.exists, "The reply should keep the conversation in the inbox")
        XCTAssertFalse(element(app, "thread-t-alias").exists)
        fair.tap()
        XCTAssertTrue(element(app, "message-body-m-alias-2").appears(within: 10), "The reply was lost")
    }

    @MainActor
    func testSuccessiveSwipesTargetTheVisibleRowsAfterScrolling() throws {
        let app = start(auth: "signed-in", gmail: "scrolling")
        XCTAssertTrue(element(app, "inbox-row-t-scroll-1").appears(within: 15))
        XCTAssertTrue(element(app, "splash-view").disappears(within: 10))
        let list = element(app, "root-view")
        let lower = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8))
        let upper = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2))
        lower.press(forDuration: 0, thenDragTo: upper, withVelocity: .slow, thenHoldForDuration: 0.2)

        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'inbox-row-t-scroll-'"))
        for right in [true, false, true, false] {
            let center = list.frame.midY
            let row = try XCTUnwrap(rows.allElementsBoundByIndex.first { abs($0.frame.midY - center) < 40 })
            let id = row.identifier
            XCTAssertNotEqual(id, "inbox-row-t-scroll-1")
            swipe(row, right: right)
            XCTAssertTrue(element(app, id).disappears(within: 5), "First swipe did not remove \(id)")
        }
    }

    @MainActor
    private func swipeTarget(for row: XCUIElement, in app: XCUIApplication) throws -> XCUIElement {
        // The accessible button can span the full cell. Its nearest container has the touch overlay's width.
        let cell = app.cells.containing(.button, identifier: row.identifier).firstMatch
        let containers = cell.otherElements.containing(.button, identifier: row.identifier)
        return try XCTUnwrap(containers.allElementsBoundByIndex.last)
    }

    @MainActor
    private func swipe(_ row: XCUIElement, right: Bool, pressing duration: TimeInterval = 0,
                       velocity: XCUIGestureVelocity = .fast) {
        let start = row.coordinate(withNormalizedOffset: CGVector(dx: right ? 0.2 : 0.8, dy: 0.5))
        let end = row.coordinate(withNormalizedOffset: CGVector(dx: right ? 0.8 : 0.2, dy: 0.5))
        start.press(forDuration: duration, thenDragTo: end, withVelocity: velocity, thenHoldForDuration: 0)
    }

    /// The first static text in `webView` whose label contains `text`.
    @MainActor
    private func text(in webView: XCUIElement, containing text: String) -> XCUIElement {
        webView.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
    }

    /// FR-25 and FR-26 in the app: an HTML newsletter renders in a web view in the thread, its script doesn't run,
    /// and its tracking pixel (declared 1 by 1) and remote stylesheet, which never load, don't hold it up.
    @MainActor
    func testAnHTMLMailRendersInAWebView() {
        let app = start(auth: "signed-in", gmail: "fixture")
        let row = element(app, "inbox-row-t-news")
        XCTAssertTrue(row.appears(within: 15), "The newsletter didn't reach the inbox")
        for open in 0..<3 {
            row.tap()

            let body = app.webViews["message-body-m-news-1"]
            XCTAssertTrue(body.appears(within: 10), "The newsletter isn't in a web view")
            XCTAssertTrue(text(in: body, containing: "The street fair is on Saturday").appears(within: 10),
                          "The newsletter's text is missing")
            XCTAssertTrue(text(in: body, containing: "Scripts in mail never run.").exists, "The script changed the mail")
            XCTAssertFalse(text(in: body, containing: "A script ran.").exists, "The script ran")
            // Sized to its content inside the thread's scroll view: the whole mail fits, down to its last line.
            XCTAssertTrue(text(in: body, containing: "Read the full programme").exists, "The mail is cut short")

            screenshot(app, open == 0 ? "html-thread" : "html-thread-reopened-\(open)")
            if open < 2 {
                let back = app.buttons.matching(NSPredicate(format: "identifier == 'BackButton' OR label == 'Inbox'")).firstMatch
                XCTAssertTrue(back.appears(within: 5))
                back.tap()
                XCTAssertTrue(row.appears(within: 10))
            }
        }
    }

    /// A mail the reader zoomed into opens again at its normal size, though its page is kept (decision 0162): once the
    /// first thread is gone, and while it is still closing. Only a real pinch shows this: WebKit undoes a zoom set in
    /// code by itself when the page is shown again.
    @MainActor
    func testAZoomedMailOpensAgainAtItsNormalSize() {
        let app = start(auth: "signed-in", gmail: "fixture")
        let row = element(app, "inbox-row-t-news")
        XCTAssertTrue(row.appears(within: 15), "The newsletter didn't reach the inbox")
        row.tap()
        let body = app.webViews["message-body-m-news-1"]
        let logo = body.images["Hollow Lane Gazette"]
        XCTAssertTrue(logo.appears(within: 10), "The logo isn't in the page")
        let width = logo.frame.width
        for pause in [3, 0] as [UInt32] {
            // WebKit can miss a pinch made just as the page appears.
            for _ in 0..<3 where logo.frame.width <= width * 1.5 {
                body.pinch(withScale: 2.5, velocity: 2)
                _ = eventually(within: 3) { logo.frame.width > width * 1.5 }
            }
            XCTAssertGreaterThan(logo.frame.width, width * 1.5, "The pinch didn't zoom the mail")
            app.buttons.matching(NSPredicate(format: "identifier == 'BackButton' OR label == 'Inbox'")).firstMatch.tap()
            sleep(pause)
            row.tap()
            XCTAssertTrue(eventually(within: 10) { logo.exists && abs(logo.frame.width - width) < 1 },
                          "The mail opened again zoomed: its logo is \(logo.frame.width) wide, not \(width)")
            screenshot(app, "zoomed-mail-reopened-after-\(pause)")
        }
    }

    /// FR-27 in the app: the receipt lists its attachments under its body, each with its name and size. A tap on
    /// its image fetches it and opens it in Quick Look, titled with its name. (That an inline image isn't listed is
    /// `AttachmentRowTests`.)
    @MainActor
    func testAnAttachmentListsAndOpensInQuickLook() {
        let app = start(auth: "signed-in", gmail: "fixture")
        let row = element(app, "inbox-row-t-receipt")
        XCTAssertTrue(row.appears(within: 15), "The receipt didn't reach the inbox")
        row.tap()
        let text = element(app, "attachment-m-receipt-1-1")
        let image = element(app, "attachment-m-receipt-1-2")
        XCTAssertTrue(text.appears(within: 10), "The receipt's text attachment isn't listed")
        XCTAssertTrue(image.exists, "The receipt's image isn't listed")
        XCTAssertTrue(text.label.contains("receipt.txt"), "Got: \(text.label)")
        XCTAssertTrue(image.label.contains("voucher.png") && image.label.contains("bytes"), "Got: \(image.label)")
        screenshot(app, "attachments")

        image.tap()
        let preview = element(app, "attachment-preview")
        XCTAssertTrue(preview.appears(within: 10), "Quick Look didn't open")
        let title = preview.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "voucher")).firstMatch
        let titled = title.appears(within: 10)
        // The image itself, which Quick Look shows once it has read the file.
        let shown = preview.images.firstMatch.appears(within: 10)
        screenshot(app, "attachment-preview")
        XCTAssertTrue(titled, "Quick Look isn't titled with the file's name: \(preview.debugDescription)")
        XCTAssertTrue(shown, "Quick Look shows no image: \(preview.debugDescription)")
        app.buttons["Done"].tap()
        XCTAssertTrue(image.appears(within: 10), "The thread isn't back once the preview closed")
    }

    /// FR-27 and FR-34 for inline images (PILLAR-140): the sync fetches the newsletter's inline logo ahead, with the
    /// thread never opened, and none of the receipt's attachments. On that kept store, with the fake Gmail offline,
    /// the newsletter shows its logo.
    @MainActor
    func testASyncedInlineImageShowsOffline() {
        let first = start(auth: "signed-in", gmail: "fixture")
        XCTAssertTrue(element(first, "inbox-row-t-news").appears(within: 15), "The newsletter didn't reach the inbox")
        // The fixture answers a fetch as it arrives, and the cache writes what it gets, so once the request is in
        // the bytes are on their way to disk; the thread opens long after.
        let fetches = element(first, "fake-gmail-attachments")
        XCTAssertTrue(fetches.holds(NSPredicate(format: "label CONTAINS %@", "m-news-1"), within: 15),
                      "The sync didn't fetch the inline logo: \(fetches.label)")
        XCTAssertFalse(fetches.label.contains("m-receipt-1"), "The sync fetched an attachment: \(fetches.label)")

        let app = start(auth: "offline", gmail: "offline", keepStore: true)
        let row = element(app, "inbox-row-t-news")
        XCTAssertTrue(row.appears(within: 10), "The cached inbox didn't show")
        row.tap()
        let body = app.webViews["message-body-m-news-1"]
        XCTAssertTrue(body.appears(within: 10), "The cached HTML thread didn't open")
        XCTAssertTrue(text(in: body, containing: "The street fair is on Saturday").appears(within: 10),
                      "The cached newsletter's text is missing")
        let logo = body.images["Hollow Lane Gazette"]
        XCTAssertTrue(logo.appears(within: 10), "The logo isn't in the page: \(body.debugDescription)")
        // Loaded, the logo is green and yellow stripes; an image that didn't load shows no colour at all.
        let shown = eventually(within: 10) { Self.colourfulShare(of: logo) > 0.5 }
        screenshot(app, "inline-image-offline")
        XCTAssertTrue(shown, "The inline logo didn't load offline (colourful share \(Self.colourfulShare(of: logo)))")
    }

    /// The share of `element`'s pixels, as a screenshot shows it, that are strongly coloured rather than white, grey
    /// or black.
    @MainActor
    private static func colourfulShare(of element: XCUIElement) -> Double {
        guard element.exists, let image = element.screenshot().image.cgImage else { return 0 }
        let (width, height) = (image.width, image.height)
        guard width > 0, height > 0 else { return 0 }
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return 0 }
        var colourful = 0
        for index in stride(from: 0, to: pixels.count, by: 4) {
            let channels = pixels[index..<index + 3]
            if Int(channels.max()!) - Int(channels.min()!) > 60 { colourful += 1 }
        }
        return Double(colourful) / Double(width * height)
    }

    /// FR-18: a row tapped while a sync is about to put a new thread above it opens the tapped row's thread.
    @MainActor
    func testATapDuringASyncOpensTheTappedThread() {
        let first = start(auth: "signed-in", gmail: "fixture")
        XCTAssertTrue(element(first, "inbox-row-t-garden").appears(within: 15))

        // From the cached inbox. The scenario's sync finds a new thread at the top, and its answer waits until this
        // test lets it go, so the tap comes before it lands however slow the runner.
        let app = start(auth: "signed-in", gmail: "arriving-held", keepStore: true)
        let garden = element(app, "inbox-row-t-garden")
        XCTAssertTrue(garden.appears(within: 10))
        // The row is mounted while the splash is still up.
        XCTAssertTrue(element(app, "splash-view").disappears(within: 10), "The splash stayed")
        XCTAssertFalse(element(app, "inbox-row-t-new").exists, "The sync ended before the tap")
        garden.tap()
        XCTAssertTrue(element(app, "thread-t-garden").appears(within: 10), "Another thread opened")

        let back = app.buttons.matching(NSPredicate(format: "identifier == 'BackButton' OR label == 'Inbox'")).firstMatch
        XCTAssertTrue(back.appears(within: 5), "No back button")
        back.tap()
        SharedApp.releaseGmail()
        XCTAssertTrue(element(app, "inbox-row-t-new").appears(within: 15), "The sync didn't land")
        garden.tap()
        XCTAssertTrue(element(app, "thread-t-garden").appears(within: 10), "Another thread opened")
    }

    /// FR-18: insertion and a reply that reorders existing rows both land while the finger is down.
    @MainActor
    func testSuccessiveTapsKeepTheirThreadIdentityDuringReordering() {
        let first = start(auth: "signed-in", gmail: "fixture")
        XCTAssertTrue(element(first, "inbox-row-t-lunch").appears(within: 15))
        let app = start(auth: "signed-in", gmail: "reordering-held", keepStore: true)
        XCTAssertTrue(element(app, "splash-view").disappears(within: 10))
        let lunch = element(app, "inbox-row-t-lunch")
        let fair = element(app, "inbox-row-t-alias")
        XCTAssertTrue(lunch.appears(within: 10))
        XCTAssertTrue(fair.appears(within: 10))
        XCTAssertGreaterThan(fair.frame.minY, lunch.frame.minY)
        XCTAssertFalse(element(app, "inbox-row-t-new").exists)

        // Touch-down releases the fake history, which inserts a row and moves the spring fair above lunch.
        lunch.press(forDuration: 5)
        XCTAssertTrue(element(app, "thread-t-lunch").appears(within: 10), "The row under the finger changed identity")
        screenshot(app, "touched-lunch-opened-during-sync")
        let back = app.buttons.matching(NSPredicate(format: "identifier == 'BackButton' OR label == 'Inbox'")).firstMatch
        XCTAssertTrue(back.appears(within: 5))
        back.tap()
        XCTAssertTrue(element(app, "inbox-row-t-new").appears(within: 15))
        let release = element(app, "root-view").value as? String ?? ""
        XCTAssertTrue(release.contains(";release-order=t-alias,t-new,t-lunch,"),
                      "The updated order wasn't observed before finger-up: \(release)")
        XCTAssertLessThan(fair.frame.minY, lunch.frame.minY, "The existing thread did not reorder")
        screenshot(app, "inbox-after-insertion-and-reorder")

        // Different IDs on successive taps catch a route retained from the first navigation as well as a
        // route based on the old row index. The moved row itself must open its own thread too.
        for id in ["t-alias", "t-lunch", "t-new"] {
            let row = element(app, "inbox-row-\(id)")
            XCTAssertTrue(row.appears(within: 10))
            row.tap()
            XCTAssertTrue(element(app, "thread-\(id)").appears(within: 10), "Wrong thread for \(id)")
            back.tap()
        }
    }

    @MainActor
    func testBulkArchiveKeepsSelectedIDsThroughReordering() {
        let first = start(auth: "signed-in", gmail: "fixture")
        XCTAssertTrue(element(first, "inbox-row-t-lunch").appears(within: 15))
        let app = start(auth: "signed-in", gmail: "reordering-held", keepStore: true)
        let lunch = element(app, "inbox-row-t-lunch")
        let fair = element(app, "inbox-row-t-alias")
        let news = element(app, "inbox-row-t-news")
        let inserted = element(app, "inbox-row-t-new")
        let select = app.buttons["inbox-select"]
        XCTAssertTrue(lunch.appears(within: 10))
        XCTAssertTrue(select.appears(within: 10))
        screenshot(app, "bulk-inbox-before")
        select.tap()
        XCTAssertFalse(inserted.exists)
        lunch.press(forDuration: 5)
        XCTAssertTrue(inserted.appears(within: 10))
        let release = element(app, "root-view").value as? String ?? ""
        XCTAssertTrue(release.contains(";release-order=t-alias,t-new,t-lunch,"))
        XCTAssertTrue(news.appears(within: 10))
        for right in [false, true] {
            swipe(fair, right: right)
            XCTAssertTrue(fair.exists, "A row swipe dispatched an edit during bulk selection")
        }
        news.tap()
        screenshot(app, "bulk-inbox-selected")

        let archive = app.buttons["inbox-bulk-archive"]
        XCTAssertTrue(archive.appears(within: 10))
        archive.tap()
        XCTAssertTrue(lunch.disappears(within: 10))
        XCTAssertTrue(news.disappears(within: 10))
        XCTAssertTrue(fair.exists)
        XCTAssertTrue(inserted.exists)
        screenshot(app, "bulk-inbox-archived")
    }

    @MainActor
    func testBulkLabelAppliesToBothConversationsAndSingleRemovalStaysLocal() {
        let app = start(auth: "signed-in", gmail: "fixture")
        let lunch = element(app, "inbox-row-t-lunch")
        let news = element(app, "inbox-row-t-news")
        let select = app.buttons["inbox-select"]
        XCTAssertTrue(lunch.appears(within: 15))
        XCTAssertTrue(news.appears(within: 10))
        select.tap()
        lunch.tap()
        news.tap()
        let labels = app.buttons["inbox-bulk-labels"]
        XCTAssertTrue(labels.appears(within: 10))
        XCTAssertTrue(labels.holds(NSPredicate(format: "enabled == true"), within: 10))
        labels.tap()
        app.buttons["Add Label"].tap()
        app.buttons["Follow Up"].tap()
        XCTAssertTrue(labels.disappears(within: 10))

        lunch.tap()
        openFixtureLabels(app)
        let remove = app.buttons["Remove Follow Up"]
        XCTAssertTrue(remove.appears(within: 10))
        remove.tap()
        openFixtureLabels(app)
        XCTAssertTrue(app.buttons["Add Follow Up"].appears(within: 10))

        let offlineApp = SharedApp.launch(auth: "offline", gmail: "offline", keepStore: true)
        let cachedNews = element(offlineApp, "inbox-row-t-news")
        XCTAssertTrue(cachedNews.appears(within: 10))
        cachedNews.tap()
        openFixtureLabels(offlineApp)
        XCTAssertTrue(offlineApp.buttons["Remove Follow Up"].appears(within: 10))
    }

    @MainActor
    private func openFixtureLabels(_ app: XCUIApplication) {
        let more = app.buttons["thread-more-actions"]
        XCTAssertTrue(more.appears(within: 10))
        more.tap()
        let labels = app.buttons["thread-labels"]
        XCTAssertTrue(labels.appears(within: 10))
        labels.tap()
    }

    @MainActor
    func testBulkTrashRemovesTwoCachedThreadsWhileOffline() {
        let first = start(auth: "signed-in", gmail: "fixture")
        XCTAssertTrue(element(first, "inbox-row-t-lunch").appears(within: 15))
        let app = start(auth: "offline", gmail: "offline", keepStore: true)
        let lunch = element(app, "inbox-row-t-lunch")
        let news = element(app, "inbox-row-t-news")
        let select = app.buttons["inbox-select"]
        XCTAssertTrue(lunch.appears(within: 10))
        XCTAssertTrue(select.appears(within: 10))
        select.tap()
        lunch.tap()
        news.tap()
        let trash = app.buttons["inbox-bulk-trash"]
        XCTAssertTrue(trash.appears(within: 10))
        trash.tap()
        XCTAssertTrue(lunch.disappears(within: 10))
        XCTAssertTrue(news.disappears(within: 10))
        XCTAssertTrue(element(app, "inbox-row-t-alias").exists)
    }

    /// FR-18: the sync-error banner waits for finger-up before moving the touched row.
    @MainActor
    func testASyncFailureDuringATapStillOpensTheTouchedThread() {
        let first = start(auth: "signed-in", gmail: "fixture")
        XCTAssertTrue(element(first, "inbox-row-t-lunch").appears(within: 15))
        let app = start(auth: "signed-in", gmail: "history-failure-held", keepStore: true)
        XCTAssertTrue(element(app, "splash-view").disappears(within: 10))
        let lunch = element(app, "inbox-row-t-lunch")
        let error = element(app, "inbox-sync-error")
        XCTAssertTrue(lunch.appears(within: 10))
        XCTAssertFalse(error.exists)

        // The upper third would be outside the row if the banner moved it down before release.
        lunch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)).press(forDuration: 5)
        XCTAssertTrue(element(app, "thread-t-lunch").appears(within: 10), "The sync failure swallowed the tap")
        let back = app.buttons.matching(NSPredicate(format: "identifier == 'BackButton' OR label == 'Inbox'")).firstMatch
        XCTAssertTrue(back.appears(within: 5))
        back.tap()
        XCTAssertTrue(error.appears(within: 10))
        let release = element(app, "root-view").value as? String ?? ""
        XCTAssertTrue(release.contains(";release-sync-error=true"),
                      "The sync failure wasn't observed before finger-up: \(release)")
    }

    /// A cancelled row touch must release pending observations, and a later tap gets its own identity.
    @MainActor
    func testDraggingARowDoesNotOpenItOrKeepTheInboxFrozen() {
        let first = start(auth: "signed-in", gmail: "fixture")
        XCTAssertTrue(element(first, "inbox-row-t-lunch").appears(within: 15))
        let app = start(auth: "signed-in", gmail: "reordering-held", keepStore: true)
        XCTAssertTrue(element(app, "splash-view").disappears(within: 10))
        let lunch = element(app, "inbox-row-t-lunch")
        XCTAssertTrue(lunch.appears(within: 10))
        let point = lunch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        XCTAssertFalse(element(app, "inbox-row-t-new").exists, "The sync ended before the drag")
        point.press(forDuration: 1, thenDragTo: point.withOffset(CGVector(dx: 60, dy: 20)))
        XCTAssertTrue(element(app, "inbox-row-t-new").appears(within: 15), "The cancelled touch kept the snapshot")
        XCTAssertFalse(element(app, "thread-t-lunch").exists, "A drag opened a thread")
        let fair = element(app, "inbox-row-t-alias")
        fair.tap()
        XCTAssertTrue(element(app, "thread-t-alias").appears(within: 10), "The next touch retained the cancelled ID")
    }

    /// Opening a row deep in a long inbox restores the exact visible anchor on return.
    @MainActor
    func testOpeningAScrolledRowKeepsTheInboxAnchor() throws {
        let app = start(auth: "signed-in", gmail: "scrolling")
        let first = element(app, "inbox-row-t-scroll-1")
        XCTAssertTrue(first.appears(within: 15))
        XCTAssertTrue(element(app, "splash-view").disappears(within: 10))
        let list = element(app, "root-view")
        let lower = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8))
        let upper = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2))
        for _ in 0..<3 {
            lower.press(forDuration: 0, thenDragTo: upper, withVelocity: .slow, thenHoldForDuration: 0.2)
        }

        let center = list.frame.midY
        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'inbox-row-t-scroll-'"))
        let row = try XCTUnwrap(rows.allElementsBoundByIndex.first { abs($0.frame.midY - center) < 40 })
        let id = String(row.identifier.dropFirst("inbox-row-".count))
        XCTAssertNotEqual(id, "t-scroll-1")
        let anchor = row.frame.minY
        screenshot(app, "scrolled-inbox-before-open")
        row.tap()
        XCTAssertTrue(element(app, "thread-\(id)").appears(within: 10), "The tapped row did not open")
        let back = app.buttons.matching(NSPredicate(format: "identifier == 'BackButton' OR label == 'Inbox'")).firstMatch
        XCTAssertTrue(back.appears(within: 5))
        back.tap()
        XCTAssertTrue(row.appears(within: 10))
        XCTAssertEqual(row.frame.minY, anchor, accuracy: 1)
        screenshot(app, "scrolled-inbox-after-back")
    }

    /// A return from the background starts a sync, which lands a new thread.
    @MainActor
    func testReturningToTheForegroundSyncs() throws {
        let app = start(auth: "signed-in", gmail: "arriving")
        XCTAssertTrue(element(app, "inbox-row-t-garden").appears(within: 15))
        // Another app in front sends this one to the background: the tests' own runner, which is already running,
        // so it comes to the front at once. (The Home button leaves the app in front on the slimmed simulators.)
        let runner = try XCTUnwrap(Bundle.main.bundleIdentifier, "The runner has no bundle ID")
        XCUIApplication(bundleIdentifier: runner).activate()
        let backgrounded = eventually(within: 15) {
            app.state == .runningBackground || app.state == .runningBackgroundSuspended
        }
        XCTAssertTrue(backgrounded, "The app didn't go to the background")
        app.activate()
        XCTAssertTrue(element(app, "inbox-row-t-new").appears(within: 15), "The foreground didn't sync")
    }

    private enum StartupInput: CaseIterable {
        case tap, archive, trash
    }

    @MainActor
    func testFirstCachedInputDuringHeldColdLaunchSync() throws {
        for input in StartupInput.allCases {
            let seed = start(auth: "signed-in", gmail: "fixture")
            XCTAssertTrue(element(seed, "inbox-row-t-lunch").appears(within: 15))
            SharedApp.endLaunch()
            let app = SharedApp.launch(auth: "signed-in", gmail: "arriving-held", keepStore: true)
            try assertFirstInput(input, app: app)
        }
    }

    @MainActor
    func testFirstCachedInputDuringHeldForegroundSync() throws {
        let runner = try XCTUnwrap(Bundle.main.bundleIdentifier)
        for input in StartupInput.allCases {
            let app = start(auth: "signed-in", gmail: "arriving-on-resume-held")
            XCTAssertTrue(element(app, "inbox-row-t-lunch").appears(within: 15))
            XCUIApplication(bundleIdentifier: runner).activate()
            XCTAssertTrue(eventually(within: 15) {
                app.state == .runningBackground || app.state == .runningBackgroundSuspended
            })
            app.activate()
            try assertFirstInput(input, app: app)
        }
    }

    @MainActor
    private func assertFirstInput(_ input: StartupInput, app: XCUIApplication) throws {
        defer { SharedApp.releaseGmail() }
        let history = element(app, "fake-gmail-history-state")
        let lunch = element(app, "inbox-row-t-lunch")
        let thread = element(app, "thread-t-lunch")
        XCTAssertTrue(history.holds(NSPredicate(format: "label == 'held'"), within: 10), "Sync did not reach the held request")
        XCTAssertTrue(lunch.exists)
        XCTAssertFalse(element(app, "inbox-row-t-new").exists)
        switch input {
        case .tap:
            lunch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            XCTAssertTrue(thread.appears(within: 10), "First input did not open the touched thread")
        case .archive, .trash:
            swipe(lunch, right: input == .archive)
            XCTAssertTrue(lunch.disappears(within: 10), "First input did not remove the touched thread")
            XCTAssertFalse(thread.exists, "The swipe also opened the touched thread")
            XCTAssertTrue(element(app, "inbox-row-t-news").exists)
        }
        XCTAssertEqual(history.label, "held")
        screenshot(app, "first-\(input)-during-held-sync")
    }

    /// Pull to refresh starts a sync, which lands a new thread.
    @MainActor
    func testPullToRefreshSyncs() {
        let app = start(auth: "signed-in", gmail: "arriving")
        XCTAssertTrue(element(app, "inbox-row-t-garden").appears(within: 15))
        // Only a sync after the scenario's first brings the new thread, so only the pull's can.
        XCTAssertFalse(element(app, "inbox-row-t-new").exists, "The new thread came before the pull")
        let list = element(app, "root-view")
        let top = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2))
        top.press(forDuration: 0.1, thenDragTo: top.withOffset(CGVector(dx: 0, dy: 400)))
        // The fake answers at once; the wait leaves room for a runner 3 to 4 times slower than a local run. It
        // checks every tenth of a second, so a pull that syncs passes as soon as the thread shows.
        XCTAssertTrue(element(app, "inbox-row-t-new").appears(within: 60), "Pull to refresh didn't sync")
    }

    /// FR-34 and NFR-1: a cached inbox opens with the network down, its threads read, and the cold launch to a
    /// usable inbox is timed.
    @MainActor
    func testACachedInboxOpensAndReadsOffline() throws {
        let first = start(auth: "signed-in", gmail: "fixture")
        XCTAssertTrue(element(first, "inbox-row-t-garden").appears(within: 15))
        SharedApp.quit(first)

        // A cold launch, the one test that needs its own: the app times it from the process's start. The tests
        // after this one share it.
        let app = SharedApp.launch(auth: "offline", gmail: "offline", keepStore: true)
        let row = element(app, "inbox-row-t-garden")
        XCTAssertTrue(row.appears(within: 10), "The cached inbox didn't show")
        // The app times its own launch, from the process's start to the first frame with threads (LaunchClock),
        // and gives it as the list's accessibility value in Debug builds.
        let list = element(app, "root-view")
        let timed = NSPredicate(format: "value BEGINSWITH %@", "launch-to-inbox-ms=")
        XCTAssertTrue(list.holds(timed, within: 10), "The launch wasn't timed; got: \(String(describing: list.value))")
        let times = (list.value as? String ?? "").replacingOccurrences(of: "launch-to-inbox-ms=", with: "")
            .split(separator: ",")
        XCTAssertEqual(times.count, 2, "Got: \(String(describing: list.value))")
        let report = XCTAttachment(string: """
            cold launch to a usable inbox from cache, Debug build under XCUITest with animations off: \
            \(times.first ?? "?") ms from the process's start, \(times.last ?? "?") ms from the app's init \
            (NFR-1 proposes under 1000 ms)
            """)
        report.lifetime = .keepAlways
        add(report)

        XCTAssertTrue(element(app, "inbox-sync-error").appears(within: 10), "No note that Gmail is unreachable")
        screenshot(app, "offline-inbox")
        row.tap()
        let body = element(app, "message-body-m-garden-1")
        XCTAssertTrue(body.appears(within: 10), "The cached thread didn't open")
        XCTAssertTrue(body.label.contains("the tulip bulbs arrive next week"), "Got: \(body.label)")
    }

    /// Criterion 1 and NFR-2 at launch: a cached inbox doesn't wait for the restore, which can wait on Google.
    @MainActor
    func testACachedInboxShowsWhileTheRestoreNeverAnswers() {
        let first = start(auth: "signed-in", gmail: "fixture")
        XCTAssertTrue(element(first, "inbox-row-t-garden").appears(within: 15))

        let app = start(auth: "restore-hangs", gmail: "fixture", keepStore: true)
        let row = element(app, "inbox-row-t-garden")
        XCTAssertTrue(row.appears(within: 10), "The cached inbox waited for the restore")
        // No sync starts before the restore answers, so nothing says Gmail can't be reached.
        XCTAssertFalse(element(app, "inbox-sync-error").appears(within: 3))
        XCTAssertTrue(element(app, "inbox-triage-unavailable").exists)
        for action in ["inbox-select", "inbox-bulk-archive", "inbox-bulk-trash", "inbox-bulk-labels"] {
            XCTAssertFalse(element(app, action).exists, "Bulk triage was available before account restoration")
        }
        for right in [false, true] {
            swipe(row, right: right)
            XCTAssertTrue(row.exists, "Triage changed the cached inbox while account restoration was held")
            XCTAssertFalse(element(app, "thread-t-garden").exists)
        }
        row.tap()
        let body = element(app, "message-body-m-garden-1")
        XCTAssertTrue(body.appears(within: 10), "The cached thread didn't open")
        XCTAssertTrue(body.label.contains("the tulip bulbs arrive next week"), "Got: \(body.label)")
    }

    /// PILLAR-97: a session whose account left the Gmail scope ungranted syncs nothing, says Pillar wasn't given
    /// access, and its button asks Google again; once granted, the inbox fills.
    @MainActor
    func testMissingGmailAccessAsksGoogleAgainThenSyncs() {
        let app = start(auth: "gmail-scope-missing", gmail: "fixture")
        let failed = element(app, "inbox-failed")
        XCTAssertTrue(failed.appears(within: 15), "No missing-access state")
        // The identifier is on the title's label, which the icon and the text share.
        XCTAssertTrue(app.staticTexts["Gmail Access Needed"].exists, "The title isn't \"Gmail Access Needed\"")
        let grant = app.buttons["inbox-grant-access"]
        XCTAssertTrue(grant.exists)
        screenshot(app, "gmail-access-needed")
        grant.tap()
        XCTAssertTrue(element(app, "inbox-row-t-lunch").appears(within: 15), "The inbox didn't fill")
    }

    /// Archive and Trash move on to the next thread, so the inbox is a tap away, unless that was the last one.
    @MainActor
    private func backToInbox(_ app: XCUIApplication) {
        let back = app.buttons["BackButton"]
        if back.exists { back.tap() }
    }
}
