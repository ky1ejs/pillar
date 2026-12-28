#if DEBUG
import Foundation
import PillarSync

/// A mail service that answers from a script, for unit tests and for UI tests (selected by a launch argument,
/// see `AppEnvironment`). Debug builds only.
public actor FakeMailServiceClient: MailServiceClient, SnoozeService {
    /// Answers to give, in order; the last one repeats. Empty means success.
    private var answers: [MailServiceError?]
    private let status: Result<ServiceAuthStatus, MailServiceError>
    package private(set) var postedCodes: [String] = []
    package private(set) var statusRequests = 0
    private var holdsNextPost = false
    private var held: CheckedContinuation<MailServiceError?, Never>?
    private var holdsNextStatus = false
    private var heldStatus: CheckedContinuation<Void, Never>?

    public init(answers: [MailServiceError?] = [], snoozeUnreachable: Bool = false) {
        self.answers = answers
        status = .success(ServiceAuthStatus(signedIn: true))
        self.snoozeUnreachable = snoozeUnreachable
    }

    package init(answers: [MailServiceError?] = [], status: Result<ServiceAuthStatus, MailServiceError>) {
        self.answers = answers
        self.status = status
        snoozeUnreachable = false
    }

    /// Makes the next post wait, in flight, until `release(answering:)`.
    package func holdNextPost() {
        holdsNextPost = true
    }

    /// Whether a post is waiting in flight.
    package var isHoldingAPost: Bool { held != nil }

    /// Finishes the held post with this answer (nil: success).
    package func release(answering answer: MailServiceError?) {
        held?.resume(returning: answer)
        held = nil
    }

    /// Makes the next status check wait, in flight, until `releaseStatus()`.
    package func holdNextStatus() {
        holdsNextStatus = true
    }

    /// Whether a status check is waiting in flight.
    package var isHoldingAStatusCheck: Bool { heldStatus != nil }

    /// Finishes the held status check with the scripted status.
    package func releaseStatus() {
        heldStatus?.resume()
        heldStatus = nil
    }

    /// Takes every device. The app's tests of `PushRegistration` use a service of their own (`TestMailService`).
    public func registerDevice(id: String, token: String, environment: String) async throws(MailServiceError) {}

    public func unregisterDevice(id: String) async throws(MailServiceError) {}

    public func postAuthCode(_ code: String) async throws(MailServiceError) {
        postedCodes.append(code)
        if holdsNextPost {
            holdsNextPost = false
            let answer = await withCheckedContinuation { held = $0 }
            if let answer { throw answer }
            return
        }
        let answer = answers.count > 1 ? answers.removeFirst() : answers.first ?? nil
        if let answer { throw answer }
    }

    private var snoozes = [String: Date]()
    private let snoozeUnreachable: Bool

    public func snoozeSchedules() throws -> SnoozeSchedules? {
        if snoozeUnreachable { throw MailServiceError.unreachable }
        return nil
    }

    public func deliverSnooze(threadID: String, returnAt: Date?) throws {
        if snoozeUnreachable { throw MailServiceError.unreachable }
        snoozes[threadID] = returnAt
    }

    public func hasAppliedSnooze(threadID: String, returnAt: Date) throws -> Bool? {
        if snoozeUnreachable { throw MailServiceError.unreachable }
        return snoozes[threadID] == returnAt
    }

    public func hasPendingSnoozeWork(threadID: String, cancelling: Bool) throws -> Bool? {
        if snoozeUnreachable { throw MailServiceError.unreachable }
        return snoozes[threadID] != nil
    }

    public func authStatus() async throws(MailServiceError) -> ServiceAuthStatus {
        statusRequests += 1
        if holdsNextStatus {
            holdsNextStatus = false
            await withCheckedContinuation { heldStatus = $0 }
        }
        return try status.get()
    }
}
#endif
