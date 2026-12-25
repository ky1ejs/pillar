#if DEBUG
import Foundation
import PillarSync

struct RegisteredDevice: Equatable, Sendable {
    var id: String
    var token: String
    var environment: String
}

/// A mail service that answers from a script, for unit tests and for UI tests (selected by a launch argument,
/// see `AppEnvironment`). Debug builds only.
actor FakeMailServiceClient: MailServiceClient, SnoozeService {
    /// Answers to give, in order; the last one repeats. Empty means success.
    private var answers: [MailServiceError?]
    private let status: Result<ServiceAuthStatus, MailServiceError>
    private(set) var postedCodes: [String] = []
    private(set) var statusRequests = 0
    /// Device registrations and removals asked of the fake, in order (`registerDevice`, `unregisterDevice`).
    private(set) var registered: [RegisteredDevice] = []
    private(set) var unregistered: [String] = []
    /// Answers for the next device calls, one each, before they succeed. Nil entries succeed.
    private var deviceAnswers: [MailServiceError?] = []
    private var holdsNextRegistration = false
    private var heldRegistration: CheckedContinuation<Void, Never>?
    private var holdsNextPost = false
    private var held: CheckedContinuation<MailServiceError?, Never>?
    private var holdsNextStatus = false
    private var heldStatus: CheckedContinuation<Void, Never>?

    init(
        answers: [MailServiceError?] = [],
        status: Result<ServiceAuthStatus, MailServiceError> = .success(ServiceAuthStatus(configured: true, signedIn: true)),
        snoozeUnreachable: Bool = false
    ) {
        self.answers = answers
        self.status = status
        self.snoozeUnreachable = snoozeUnreachable
    }

    /// Makes the next post wait, in flight, until `release(answering:)`.
    func holdNextPost() {
        holdsNextPost = true
    }

    /// Whether a post is waiting in flight.
    var isHoldingAPost: Bool { held != nil }

    /// Finishes the held post with this answer (nil: success).
    func release(answering answer: MailServiceError?) {
        held?.resume(returning: answer)
        held = nil
    }

    /// Makes the next status check wait, in flight, until `releaseStatus()`.
    func holdNextStatus() {
        holdsNextStatus = true
    }

    /// Whether a status check is waiting in flight.
    var isHoldingAStatusCheck: Bool { heldStatus != nil }

    /// Finishes the held status check with the scripted status.
    func releaseStatus() {
        heldStatus?.resume()
        heldStatus = nil
    }

    /// Makes the next device calls answer these, in order, before they succeed again.
    func failNextDeviceCalls(_ answers: [MailServiceError?]) {
        deviceAnswers = answers
    }

    /// Makes the next `registerDevice` wait, in flight, until `releaseRegistration()`; it then succeeds.
    func holdNextRegistration() {
        holdsNextRegistration = true
    }

    /// Whether a `registerDevice` is waiting in flight.
    var isHoldingARegistration: Bool { heldRegistration != nil }

    func releaseRegistration() {
        heldRegistration?.resume()
        heldRegistration = nil
    }

    func registerDevice(id: String, token: String, environment: String) async throws(MailServiceError) {
        registered.append(RegisteredDevice(id: id, token: token, environment: environment))
        if holdsNextRegistration {
            holdsNextRegistration = false
            await withCheckedContinuation { heldRegistration = $0 }
            return
        }
        if !deviceAnswers.isEmpty, let answer = deviceAnswers.removeFirst() { throw answer }
    }

    func unregisterDevice(id: String) async throws(MailServiceError) {
        unregistered.append(id)
        if !deviceAnswers.isEmpty, let answer = deviceAnswers.removeFirst() { throw answer }
    }

    func postAuthCode(_ code: String) async throws(MailServiceError) {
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

    func snoozeSchedules() throws -> SnoozeSchedules? {
        if snoozeUnreachable { throw MailServiceError.unreachable }
        return nil
    }

    func deliverSnooze(threadID: String, returnAt: Date?) throws {
        if snoozeUnreachable { throw MailServiceError.unreachable }
        snoozes[threadID] = returnAt
    }

    func hasAppliedSnooze(threadID: String, returnAt: Date) throws -> Bool? {
        if snoozeUnreachable { throw MailServiceError.unreachable }
        return snoozes[threadID] == returnAt
    }

    func hasPendingSnoozeWork(threadID: String, cancelling: Bool) throws -> Bool? {
        if snoozeUnreachable { throw MailServiceError.unreachable }
        return snoozes[threadID] != nil
    }

    func authStatus() async throws(MailServiceError) -> ServiceAuthStatus {
        statusRequests += 1
        if holdsNextStatus {
            holdsNextStatus = false
            await withCheckedContinuation { heldStatus = $0 }
        }
        return try status.get()
    }
}
#endif
