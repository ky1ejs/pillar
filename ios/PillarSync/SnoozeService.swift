import Foundation

/// The snooze scheduler's independent delivery lane. Pillar supplies the generated service client.
public protocol SnoozeService: Sendable {
    func deliverSnooze(threadID: String, returnAt: Date?) async throws
    /// Nil means the service predates reporting whether a schedule reached Gmail.
    func hasAppliedSnooze(threadID: String, returnAt: Date) async throws -> Bool?
    /// A nil cancellation status means the service predates cancellation tracking.
    func hasPendingSnoozeWork(threadID: String, cancelling: Bool) async throws -> Bool?
}
