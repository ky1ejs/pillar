import AppKit
import MailFeature
import PillarAuth
import PillarRoot
import PillarStore
import PillarSync
import SwiftUI
import Testing
@testable import PillarMac

/// When the Mac app syncs (PILLAR-281): at activation, on a timer, by menu and when the network comes back, on the fake Gmail
/// and a clock that only the test moves (decision 0176). In `MacRootTests`' suite, since the fake Gmail is one for the
/// process.
extension MacRootTests {
    /// How many requests of `path` the fake Gmail has had since `launch` started it. The launch's own full sync asks for
    /// `history` once, at its end; every later one asks for it as the first thing it does.
    static func requests(_ path: String) -> Int {
        FakeGmailServer.requests.filter { $0 == path }.count
    }

    /// A signed-in window whose timer waits on `clock`, once the launch's sync is over, with the send-as list it fetches
    /// last, and the timer is asleep.
    /// - Parameter mail: the mail to show, on the launch's session; nil for the launch's own.
    func openSignedIn(
        _ clock: ManualClock, isOnline: Bool = true, mail: (AppSession) throws -> MailModel? = { _ in nil }
    ) async throws -> (root: AppRoot, mail: MailModel, schedule: SyncSchedule, window: TestWindow) {
        let root = launch("signed-in")
        let mail = try mail(root.session) ?? root.mail
        let schedule = SyncSchedule(session: root.session, mail: mail, clock: clock) { isOnline }
        let window = TestWindow(MainWindowView(session: root.session, mail: mail, schedule: schedule))
        try await eventually(seen: { "\(window.lists)" }) {
            try window.lists.contains(Self.fixture.count) && !mail.store.sendableAddresses().isEmpty
        }
        try await waitUntilTimerIsAsleep(clock, mail)
        return (root, mail, schedule, window)
    }

    /// Mail as a test host's launch has it, but for the queue's clock, which is `clock` too: a queued edit that failed is
    /// due again when the test says, not when 5 s have passed.
    private func mail(_ session: AppSession, queueOn clock: ManualClock) throws -> MailModel {
        let client = GmailClient(tokens: session, baseURL: FakeGmailServer.baseURL, session: FakeGmailServer.start(.fixture))
        let store = try MailStore.inMemory()
        let (date, start) = (Date.now, clock.now)
        let syncer = SyncEngine(
            client: client, store: store, accountID: { session.auth.mailAccountID },
            archiveNow: { date + start.duration(to: clock.now) / .seconds(1) })
        return MailModel(
            store: store, syncer: syncer, attachments: FakeAttachmentCache(),
            sender: MailSenders.gmail(client: client, store: store, syncer: syncer),
            drafts: DraftStore(url: folder.appending(path: "Draft.json")))
    }

    /// Waits for the timer to have gone round and be asleep again, so a sync it was going to start has ended, and for any
    /// other sync of `mail` to end: the timer starts none at the end of an interval while one runs.
    func waitUntilTimerIsAsleep(_ clock: ManualClock, _ mail: MailModel) async throws {
        try await eventually(seen: { "\(clock.sleepers) sleeping, idle: \(mail.isIdle)" }) {
            clock.sleepers == 1 && mail.isIdle
        }
    }

    // MARK: The timer

    @Test func aSyncRunsAfterSixtySecondsOfFakeTime() async throws {
        defer { cleanUp() }
        let clock = ManualClock()
        let (root, mail, _, window) = try await openSignedIn(clock)
        defer { window.close() }
        let before = Self.requests("history")

        clock.advance(by: .seconds(59))
        try await waitUntilTimerIsAsleep(clock, mail)
        #expect(Self.requests("history") == before)

        clock.advance(by: .seconds(1))
        try await eventually { Self.requests("history") == before + 1 }
        try await waitUntilTimerIsAsleep(clock, mail)
        #expect(root.mail.syncNote == nil)
    }

    /// A sync Gmail hasn't answered yet is one running, whoever started it: the interval ends meanwhile and starts nothing.
    @Test func theTimerStartsNoSyncWhileOneRuns() async throws {
        defer { cleanUp() }
        let clock = ManualClock()
        let (_, _, schedule, window) = try await openSignedIn(clock)
        defer { FakeGmailServer.releaseHeldAnswers(); window.close() }
        FakeGmailServer.serve(.held)
        let menu = Task { await schedule.resume() }
        try await eventually { Self.requests("history") == 1 }

        clock.advance(by: MailSyncTimer.interval)
        try await eventually { clock.sleepers == 1 }
        #expect(Self.requests("history") == 1)

        FakeGmailServer.releaseHeldAnswers()
        await menu.value
        clock.advance(by: MailSyncTimer.interval)
        try await eventually { Self.requests("history") == 2 }
    }

    @Test func noTimerRunsWithNoWindowOpen() async throws {
        defer { cleanUp() }
        let clock = ManualClock()
        let (_, _, schedule, window) = try await openSignedIn(clock)
        let before = Self.requests("history")

        window.close()

        try await eventually(seen: { "\(schedule.windowsOpen) windows, \(clock.sleepers) sleeping" }) {
            schedule.windowsOpen == 0 && clock.sleepers == 0
        }
        clock.advance(by: MailSyncTimer.interval * 5)
        #expect(!schedule.maySync)
        #expect(Self.requests("history") == before)
    }

    /// While the Mac sleeps no timer runs and nothing else syncs. Waking syncs once, not once for each interval slept
    /// through: at once if the network is there, as when it came back before the Mac counted as awake, and otherwise when
    /// it returns.
    @Test(arguments: [true, false])
    func noTimerRunsWhileTheMacSleepsAndOneSyncFollowsItsWaking(isOnline: Bool) async throws {
        defer { cleanUp() }
        let clock = ManualClock()
        let (_, mail, schedule, window) = try await openSignedIn(clock, isOnline: isOnline)
        defer { window.close() }
        let before = Self.requests("history")

        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.willSleepNotification, object: NSWorkspace.shared)
        try await eventually { schedule.isAsleep && clock.sleepers == 0 }
        clock.advance(by: MailSyncTimer.interval * 10)
        await schedule.resume()
        #expect(Self.requests("history") == before)

        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: NSWorkspace.shared)
        if !isOnline {
            try await waitUntilTimerIsAsleep(clock, mail)
            #expect(Self.requests("history") == before)
            await schedule.resume()
        }
        try await eventually { Self.requests("history") == before + 1 }
        try await waitUntilTimerIsAsleep(clock, mail)
        clock.advance(by: MailSyncTimer.interval)
        try await eventually { Self.requests("history") > before + 1 }
        try await waitUntilTimerIsAsleep(clock, mail)
        #expect(Self.requests("history") == before + 2)
    }

    /// Signed out, signing in and not configured have no mail: no timer runs, until a sign-in succeeds.
    @Test func noTimerRunsUntilSomeoneIsSignedIn() async throws {
        defer { cleanUp() }
        let clock = ManualClock()
        let root = launch("signed-out")
        let schedule = SyncSchedule(session: root.session, mail: root.mail, clock: clock)
        let window = TestWindow(MainWindowView(session: root.session, mail: root.mail, schedule: schedule))
        defer { window.close() }
        try await eventually { root.session.auth.state == .signedOut(nil) && schedule.windowsOpen == 1 }
        #expect(clock.sleepers == 0 && !schedule.maySync)

        try await eventually { try window.pressReturn() }
        try await eventually { try root.mail.store.hasSynced() && clock.sleepers == 1 }
        #expect(schedule.maySync)
    }

    @Test func noTimerRunsInABuildWithNoConfig() async throws {
        defer { cleanUp() }
        let clock = ManualClock()
        let root = launch("not-configured")
        let schedule = SyncSchedule(session: root.session, mail: root.mail, clock: clock)
        let window = TestWindow(MainWindowView(session: root.session, mail: root.mail, schedule: schedule))
        defer { window.close() }
        try await eventually { root.session.auth.state != .starting && schedule.windowsOpen == 1 }

        clock.advance(by: MailSyncTimer.interval * 3)
        #expect(clock.sleepers == 0 && !schedule.maySync)
        #expect(Self.requests("history") == 0)
    }

    /// A sync under way when someone signs out ends with nothing of the account written after it, and the timer is gone.
    @Test func signingOutEndsASyncUnderWayAndTheTimer() async throws {
        defer { cleanUp() }
        let clock = ManualClock()
        let (root, _, _, window) = try await openSignedIn(clock)
        defer { FakeGmailServer.releaseHeldAnswers(); window.close() }
        FakeGmailServer.serve(.held)
        clock.advance(by: MailSyncTimer.interval)
        try await eventually { Self.requests("history") == 1 }

        await root.session.auth.signOut()
        // Gmail answers the request the sync was waiting for, after the account is gone.
        FakeGmailServer.releaseHeldAnswers()
        try await eventually(seen: { "\(clock.sleepers) sleeping" }) { clock.sleepers == 0 }

        #expect(root.session.auth.state == .signedOut(nil))
        #expect(root.mail.threads.isEmpty)
        #expect(try root.mail.store.historyID() == nil)
        #expect(try !root.mail.store.hasSynced())
        let asked = FakeGmailServer.requests.count
        clock.advance(by: MailSyncTimer.interval * 2)
        #expect(FakeGmailServer.requests.count == asked)
    }

    // MARK: Coming forward

    /// Coming forward after the app was left syncs, once the session is there, and once for each time it was left. Its
    /// first coming forward is the launch's, whose sync the window has made.
    @Test func aSyncRunsWhenTheAppComesForward() async throws {
        defer { cleanUp() }
        let clock = ManualClock()
        let (_, mail, schedule, window) = try await openSignedIn(clock)
        defer { window.close() }
        let before = Self.requests("history")

        // With no wait between them, so that another app that comes to the front on this Mac can't add a leaving of its own.
        _ = schedule.takeWasInactive()
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)

        try await eventually { Self.requests("history") > before }
        try await waitUntilTimerIsAsleep(clock, mail)
        #expect(Self.requests("history") == before + 1)
    }

    /// Nothing syncs before the session is there: an app that is signed out has none to recover, and asks Gmail nothing.
    @Test func comingForwardSyncsNothingWhileSignedOut() async throws {
        defer { cleanUp() }
        let root = launch("signed-out")
        let schedule = SyncSchedule(session: root.session, mail: root.mail, clock: ManualClock())
        let window = TestWindow(MainWindowView(session: root.session, mail: root.mail, schedule: schedule))
        defer { window.close() }
        try await eventually { root.session.auth.state == .signedOut(nil) && schedule.windowsOpen == 1 }

        NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        await schedule.resume()

        #expect(FakeGmailServer.requests.isEmpty)
    }

    // MARK: Get New Mail

    /// The Mailbox menu's Get New Mail is Shift-Command-N, and no other item of the menu bar has that key.
    @Test func getNewMailIsShiftCommandNAndNothingElseIs() throws {
        func items(in menu: NSMenu) -> [NSMenuItem] { menu.items.flatMap { [$0] + ($0.submenu.map(items) ?? []) } }
        let bar = try #require(NSApp.mainMenu)
        let all = items(in: bar)
        let shortcut = NSEvent.ModifierFlags([.command, .shift])
        let taking = all.filter { $0.keyEquivalent.lowercased() == "n" && $0.keyEquivalentModifierMask == shortcut }

        #expect(taking.map(\.title) == ["Get New Mail"])
        let menu = try #require(bar.items.first { $0.title == "Mailbox" }?.submenu)
        #expect(menu.items.map(\.title) == ["Get New Mail"])
        #expect(taking.first?.menu === menu)
    }

    @Test func getNewMailSyncsWhileAWindowIsOpenAndNotWithoutOne() async throws {
        defer { cleanUp() }
        let clock = ManualClock()
        let (_, _, schedule, window) = try await openSignedIn(clock)
        let before = Self.requests("history")
        #expect(schedule.maySync)

        await schedule.resume()
        #expect(Self.requests("history") == before + 1)

        window.close()
        try await eventually { schedule.windowsOpen == 0 }
        #expect(!schedule.maySync)
        await schedule.resume()
        #expect(Self.requests("history") == before + 1)
    }

    // MARK: Offline

    /// Gmail can't be reached: the window says so over the mail it lists, offers Try Again, and the note goes when a sync
    /// works.
    @Test func anOfflineSyncShowsTheNoteAndTryAgainGoesWhenASyncWorks() async throws {
        defer { cleanUp() }
        let clock = ManualClock()
        let (root, _, _, window) = try await openSignedIn(clock)
        defer { window.close() }
        #expect(window.isEnabled("inbox-retry") == nil)

        FakeGmailServer.serve(.offline)
        clock.advance(by: MailSyncTimer.interval)
        let inbox = try #require(window.tables.last)
        func rows() throws -> String { try window.labels(ofRowsIn: inbox).joined(separator: "\n") }
        try await eventually(seen: { (try? rows()) ?? "" }) {
            root.mail.syncNote != nil && window.isEnabled("inbox-retry") == true
        }

        let shown = try rows()
        #expect(shown.contains("Gmail can't be reached. Mail on this Mac can still be read."), "\(shown)")
        // The mail stays.
        #expect(root.mail.threads.map(\.id) == Self.fixture)
        // Its rows are the note's and the mail's.
        #expect(window.lists.last == Self.fixture.count + 2)

        FakeGmailServer.serve(.fixture)
        #expect(window.press("inbox-retry"))
        try await eventually { root.mail.syncNote == nil && window.isEnabled("inbox-retry") == nil }
    }

    /// The edits and sends made while Gmail couldn't be reached go out once it can, through the shared engine's sync, by
    /// the network's return or by the timer, whichever comes first. Only a sync asks for `history`, so the archives Gmail had
    /// by then went out with the one the trigger started, not on the queue's own retry.
    @Test(arguments: [false, true])
    func aQueuedArchiveAndAQueuedSendGoOutWhenGmailIsBack(byTheTimer: Bool) async throws {
        defer { cleanUp() }
        let clock = ManualClock()
        let (root, mail, schedule, window) = try await openSignedIn(clock) { try self.mail($0, queueOn: clock) }
        defer { window.close() }
        let primary = try #require(try mail.store.sendableAddresses().first { $0.isPrimary })
        FakeGmailServer.serve(.offline)

        let account = try #require(root.session.auth.mailAccountID)
        try await mail.syncer.archive(threadID: "t-lunch", accountID: account)
        let lunch = OutgoingMail(
            draftID: UUID(), from: EmailAddress(address: primary.address), to: [EmailAddress(address: "ada@example.com")],
            subject: "Lunch on Friday", body: "Noon works.")
        #expect(try await mail.sender.send(lunch, threadID: nil) == .queued)
        try await eventually(seen: { window.text }) { window.text.contains("Mail queued until Gmail is reachable.") }
        // Both have had the one try they get at once: the archive has a time to go again, and the send was looked up.
        try await eventually(seen: { "\(FakeGmailServer.requests)" }) {
            try mail.store.pendingArchives(accountID: account).first?.retryAt != nil && Self.requests("messages") == 1
        }

        FakeGmailServer.serve(.fixture)
        if byTheTimer {
            clock.advance(by: MailSyncTimer.interval)
        } else {
            // Past the archive's retry, and short of the timer's interval.
            clock.advance(by: .seconds(10))
            var report: (@Sendable (Bool) -> Void)?
            let monitor = PillarMacApp.makeNetworkMonitor(schedule: schedule) { update in
                report = update
                return {}
            }
            defer { withExtendedLifetime(monitor) {} }
            report?(false)
            report?(true)
        }

        try await eventually(seen: { "\(FakeGmailServer.requests)" }) {
            Self.requests("history") == 1 && FakeGmailServer.received.count == 1 && mail.outgoingNotes.isEmpty
        }
        #expect(FakeGmailServer.archivesBeforeHistory == ["m-lunch-1", "m-lunch-2"])
        #expect(!mail.threads.map(\.id).contains("t-lunch"))
    }

    // MARK: Battery and quota

    /// An idle sync, with nothing new in Gmail, is one request to it that matters: the history list. Its other calls come
    /// off the sync's path and only some syncs make them. The timer's 60 seconds are 1 440 such syncs a day.
    @Test func anIdleSyncAsksGmailForItsHistoryOnce() async throws {
        defer { cleanUp() }
        let clock = ManualClock()
        let (_, _, _, window) = try await openSignedIn(clock)
        defer { window.close() }
        let before = FakeGmailServer.requests.count

        clock.advance(by: MailSyncTimer.interval)
        try await eventually(seen: { "\(FakeGmailServer.requests)" }) { Self.requests("settings/sendAs") >= 2 }

        let idle = Array(FakeGmailServer.requests.dropFirst(before))
        #expect(idle == ["history", "settings/sendAs"], "\(idle)")
    }

    // MARK: Captures

    /// The offline window on fixture mail: Gmail can't be reached and a send waits in the outbox, over the inbox as it was.
    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua])
    func theOfflineWindowCaptures(appearance: NSAppearance.Name) async throws {
        defer { cleanUp() }
        let clock = ManualClock()
        let (root, _, schedule, window) = try await openSignedIn(clock)
        let primary = try #require(try root.mail.store.sendableAddresses().first { $0.isPrimary })
        FakeGmailServer.serve(.offline)
        _ = try await root.mail.sender.send(
            OutgoingMail(
                draftID: UUID(), from: EmailAddress(address: primary.address),
                to: [EmailAddress(address: "ada@example.com")], subject: "Lunch on Friday", body: "Noon works."),
            threadID: nil)
        clock.advance(by: MailSyncTimer.interval)
        try await eventually { root.mail.syncNote != nil && !root.mail.outgoingNotes.isEmpty }
        window.close()

        let shown = MainWindowView(session: root.session, mail: root.mail, schedule: schedule).environment(\.appearsActive, true)
        try capture(
            shown, named: "inbox-offline-" + (appearance == .aqua ? "light" : "dark"), size: CGSize(width: 1100, height: 720),
            appearance: appearance)
    }
}
