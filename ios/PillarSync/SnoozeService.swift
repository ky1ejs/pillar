import Foundation

/// The snooze scheduler's independent delivery lane. Pillar supplies the generated service client.
public protocol SnoozeService: Sendable {
    func deliverSnooze(threadID: String, returnAt: Date?) async throws
    func scheduledSnoozeThreads() async throws -> Set<String>
}
