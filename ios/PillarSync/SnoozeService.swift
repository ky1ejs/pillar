import Foundation

/// The snooze scheduler's independent delivery lane. Pillar supplies the generated service client.
public protocol SnoozeService: Sendable {
    func snoozeSchedules() async throws -> SnoozeSchedules?
    func deliverSnooze(threadID: String, returnAt: Date?) async throws
    /// Nil means the service predates reporting whether a schedule reached Gmail.
    func hasAppliedSnooze(threadID: String, returnAt: Date) async throws -> Bool?
    /// A nil cancellation status means the service predates cancellation tracking.
    func hasPendingSnoozeWork(threadID: String, cancelling: Bool) async throws -> Bool?
}

/// A complete scheduler response. Older services may omit pending cancellation status.
public struct SnoozeSchedules: Sendable {
    public let returnTimes: [String: Date]
    public let cancellingThreadIDs: Set<String>?

    public init(returnTimes: [String: Date], cancellingThreadIDs: Set<String>?) {
        self.returnTimes = returnTimes
        self.cancellingThreadIDs = cancellingThreadIDs
    }
}

#if DEBUG
extension SnoozeService {
    public func snoozeSchedules() async throws -> SnoozeSchedules? { nil }
}
#endif
