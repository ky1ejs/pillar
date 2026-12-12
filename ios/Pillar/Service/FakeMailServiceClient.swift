#if DEBUG
import Foundation

/// A mail service that answers from a script, for unit tests and for UI tests (selected by a launch argument,
/// see `AppEnvironment`). Debug builds only.
actor FakeMailServiceClient: MailServiceClient {
    /// Answers to give, in order; the last one repeats. Empty means success.
    private var answers: [MailServiceError?]
    private(set) var postedCodes: [String] = []

    init(answers: [MailServiceError?] = []) {
        self.answers = answers
    }

    func postAuthCode(_ code: String) async throws(MailServiceError) {
        postedCodes.append(code)
        let answer = answers.count > 1 ? answers.removeFirst() : answers.first ?? nil
        if let answer { throw answer }
    }
}
#endif
