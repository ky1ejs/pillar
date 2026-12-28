import Darwin
import Foundation
import os

/// Times a launch to a usable inbox (NFR-1), to the first time the inbox shows threads: from the process's start, as
/// the kernel records it, and from the app's `init`, which leaves out loading the process and its frameworks.
/// Logged once per launch; Debug builds also give it to UI tests.
@MainActor
public enum LaunchClock {
    public struct Times: Sendable {
        public var sinceProcessStart: Duration
        public var sinceAppInit: Duration
    }

    private static var appInit: ContinuousClock.Instant?
    private static var measured = false

    /// Call from the app's `init`.
    public static func appStarted() {
        appInit = .now
    }

    /// Call when the inbox shows threads. Returns the times the first time only.
    public static func inboxShown() -> Times? {
        guard !measured, let appInit, let start = processStart() else { return nil }
        measured = true
        let times = Times(
            sinceProcessStart: .seconds(Date.now.timeIntervalSince(start)), sinceAppInit: .now - appInit)
        Logger(subsystem: "dev.kylejs.pillar", category: "launch").info("""
            launch to a usable inbox: \(milliseconds(times.sinceProcessStart)) ms from the process's start, \
            \(milliseconds(times.sinceAppInit)) ms from the app's init
            """)
        return times
    }

    public static func milliseconds(_ duration: Duration) -> Int {
        Int(duration / .milliseconds(1))
    }

    /// When this process started.
    private static func processStart() -> Date? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0 else { return nil }
        let time = info.kp_proc.p_un.__p_starttime
        return Date(timeIntervalSince1970: TimeInterval(time.tv_sec) + TimeInterval(time.tv_usec) / 1_000_000)
    }
}
