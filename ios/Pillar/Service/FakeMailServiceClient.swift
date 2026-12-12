#if DEBUG
import Foundation

/// A mail service that answers from a script, for unit tests and for UI tests (selected by a launch argument,
/// see `AppEnvironment`). Debug builds only.
actor FakeMailServiceClient: MailServiceClient {
    /// Answers to give, in order; the last one repeats. Empty means success.
    private var answers: [MailServiceError?]
    private let status: Result<ServiceAuthStatus, MailServiceError>
    private(set) var postedCodes: [String] = []
    private(set) var statusRequests = 0
    private var holdsNextPost = false
    private var held: CheckedContinuation<MailServiceError?, Never>?
    private var holdsNextStatus = false
    private var heldStatus: CheckedContinuation<Void, Never>?

    init(
        answers: [MailServiceError?] = [],
        status: Result<ServiceAuthStatus, MailServiceError> = .success(ServiceAuthStatus(configured: true, signedIn: true))
    ) {
        self.answers = answers
        self.status = status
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
