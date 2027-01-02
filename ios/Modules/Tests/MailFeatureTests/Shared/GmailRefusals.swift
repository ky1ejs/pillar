import MailFeature
import PillarSync

/// Gmail's refusals of a sync that the inbox tells apart.
enum GmailRefusals {
    static let apiDisabled = GmailError.http(status: 403, reason: GmailErrorReason(
        reason: "accessNotConfigured", status: "PERMISSION_DENIED", details: ["SERVICE_DISABLED"]))
    static let scopeMissing = GmailError.http(status: 403, reason: GmailErrorReason(
        reason: "insufficientPermissions", status: "PERMISSION_DENIED", details: ["ACCESS_TOKEN_SCOPE_INSUFFICIENT"]))

    static func rateLimited(retryAfter: Duration) -> GmailError {
        var reason = GmailErrorReason(reason: "rateLimitExceeded")
        reason.retryAfter = retryAfter
        return .http(status: 403, reason: reason)
    }
}

/// A syncer that fails with `error` while it is set, and succeeds once it is nil.
final class Failing: MailSyncing, @unchecked Sendable {
    var error: (any Error)?
    private(set) var syncs = 0

    init(error: any Error) {
        self.error = error
    }

    func sync() async throws -> SyncEngine.Outcome {
        syncs += 1
        if let error { throw error }
        return .full
    }

    func cancel() async {}
    func cancelSync() async {}
}
