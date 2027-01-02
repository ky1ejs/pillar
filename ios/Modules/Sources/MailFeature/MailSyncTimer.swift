import Foundation

/// Syncs the mail on a timer, for an app with no push: every `interval` for as long as the task that runs it lives.
///
/// The timer starts no sync while one is running, whoever started that one, and it waits a whole interval again after
/// each. So a sync slower than the interval, or a clock that jumps, never queues a second one behind the first: what
/// the timer missed while it slept isn't made up. After a refusal from Gmail it skips intervals too
/// (`MailModel.maySyncAfter`).
///
/// The app decides when the timer may run: it runs `run()` in a task and cancels the task when no window is open, the
/// Mac sleeps or no one is signed in.
@MainActor
public struct MailSyncTimer {
    /// The time between the timer's syncs (decision 0198, which says what one costs).
    public static let interval = Duration.seconds(60)

    private let mail: MailModel
    private let clock: any Clock<Duration>
    private let mayRun: @MainActor () -> Bool

    /// - Parameters:
    ///   - clock: what the timer waits on. Tests pass a `ManualClock`, so none waits for real time (decision 0176).
    ///   - mayRun: asked as each interval ends, before its sync starts. False skips that sync: the task that runs the
    ///     timer is being cancelled, but hasn't been yet.
    public init(
        mail: MailModel, clock: any Clock<Duration> = ContinuousClock(), mayRun: @escaping @MainActor () -> Bool = { true }
    ) {
        self.mail = mail
        self.clock = clock
        self.mayRun = mayRun
    }

    /// Syncs once each interval until the task is cancelled. Returns when it is.
    public func run() async {
        while !Task.isCancelled {
            do {
                try await clock.sleep(for: Self.interval)
            } catch {
                return
            }
            guard !Task.isCancelled, mayRun(), !mail.isSyncing, mail.maySyncAfter(Self.interval) else { continue }
            await mail.refresh()
        }
    }
}
