import AppKit
import MailFeature
import Observation
import PillarRoot
import SwiftUI

/// When the Mac app syncs besides its launch's and the mail window's own: when it comes forward, when the network comes
/// back, on Get New Mail and every `MailSyncTimer.interval` (decision 0198). The Mac has no push yet, so these are all
/// that keep its mail current.
///
/// Every one of them waits for a window of mail to be open, and for the Mac to be awake, and a signed-out, signing-in or
/// unconfigured app has no mail to sync. A timer started in a window that closes, or by a sign-in that ends, is
/// cancelled with it. Nothing here registers for push, a login item or background activity.
@MainActor @Observable
final class SyncSchedule {
    private let session: AppSession
    private let mail: MailModel
    @ObservationIgnored private let clock: any Clock<Duration>
    /// The main windows on screen.
    private(set) var windowsOpen = 0
    private(set) var isAsleep = false
    /// Whether the app has been in the background since it last came forward. Its launch's first coming forward syncs
    /// nothing: the window's first sync is the launch's.
    @ObservationIgnored private var wasInactive = false

    /// - Parameter clock: what the timer waits on. Tests pass a `ManualClock`.
    init(session: AppSession, mail: MailModel, clock: any Clock<Duration> = ContinuousClock()) {
        self.session = session
        self.mail = mail
        self.clock = clock
    }

    /// Whether a sync may start: a window is open, the Mac is awake and someone is signed in.
    var maySync: Bool { windowsOpen > 0 && !isAsleep && session.auth.isSignedIn }

    func windowAppeared() { windowsOpen += 1 }
    func windowDisappeared() { windowsOpen = max(0, windowsOpen - 1) }
    func macSlept(_ asleep: Bool) { isAsleep = asleep }

    /// Syncs every interval until cancelled. The window's task runs it while `maySync` holds and restarts it, with a whole
    /// interval to wait, when that changes: a Mac that wakes does not run the syncs it slept through.
    func runTimer() async {
        await MailSyncTimer(mail: mail, clock: clock) { [self] in maySync }.run()
    }

    func appResigned() { wasInactive = true }

    /// Whether the app was left since it last came forward, and from now on it wasn't. Read as it comes forward, not when
    /// the work it starts gets to run.
    func takeWasInactive() -> Bool {
        defer { wasInactive = false }
        return wasInactive
    }

    /// The app came forward: recovers the sign-in (`AuthModel.resume`), and once that has a session, syncs if `syncs`: if the
    /// app had been left.
    func appBecameActive(syncing syncs: Bool) async {
        await session.auth.resume {
            if syncs, self.maySync { await self.mail.refresh() }
        }
    }

    /// The network came back: recovers the sign-in, then syncs, which sends what was queued while it was down.
    func networkReturned() async {
        await session.auth.resume {
            if self.maySync { await self.mail.refresh() }
        }
    }

    /// Whether the Mailbox menu's Get New Mail can run.
    var canGetNewMail: Bool { maySync }

    /// Get New Mail (Shift-Command-N).
    func getNewMail() async {
        guard canGetNewMail else { return }
        await mail.refresh()
    }
}

/// Runs the schedule's timer while the window it is on is open, and tells the schedule when the Mac sleeps and wakes.
struct SyncsWhileOpen: ViewModifier {
    let schedule: SyncSchedule

    func body(content: Content) -> some View {
        content
            .onAppear { schedule.windowAppeared() }
            .onDisappear { schedule.windowDisappeared() }
            .task(id: schedule.maySync) {
                if schedule.maySync { await schedule.runTimer() }
            }
            .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)) { _ in
                schedule.macSlept(true)
            }
            .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in
                schedule.macSlept(false)
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
                schedule.appResigned()
            }
    }
}
