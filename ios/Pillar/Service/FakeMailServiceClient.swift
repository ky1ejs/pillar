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

    init(
        answers: [MailServiceError?] = [],
        status: Result<ServiceAuthStatus, MailServiceError> = .success(ServiceAuthStatus(configured: true, signedIn: true))
    ) {
        self.answers = answers
        self.status = status
    }

    func postAuthCode(_ code: String) async throws(MailServiceError) {
        postedCodes.append(code)
        let answer = answers.count > 1 ? answers.removeFirst() : answers.first ?? nil
        if let answer { throw answer }
    }

    func authStatus() async throws(MailServiceError) -> ServiceAuthStatus {
        statusRequests += 1
        return try status.get()
    }
}
#endif
