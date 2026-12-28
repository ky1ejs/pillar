import Foundation
import PillarStore
import PillarSync
import Testing
@testable import MailFeature

/// PILLAR-97: what the mail says and reports when Gmail refuses the sync, with no view.
/// `ios/PillarTests/Mail/SyncFailureTests.swift` has the tests that show the inbox.
@MainActor
struct SyncFailureTests {
    private func failedModel(_ error: any Error & Sendable) async throws -> MailModel {
        let mail = MailModel(store: try MailStore.inMemory(), syncer: ScriptedSyncer { throw error })
        await mail.refresh()
        return mail
    }

    /// Criterion 3: the missing scope as Google reports it at sign-in, before any Gmail call, reads the same way.
    @Test func aMissingScopeFromSignInOffersToAskGoogleAgain() async throws {
        let mail = try await failedModel(AccessTokenError.missingGmailAccess)
        guard case .failed(let message) = mail.content else {
            Issue.record("expected the failed state, got \(mail.content)")
            return
        }
        #expect(message.contains("wasn't given access to Gmail"))
        #expect(mail.needsGmailAccess)
        #expect(mail.lastFailureDiagnostic == "AccessTokenError.missingGmailAccess")
    }

    /// Gmail still refusing what Google lists as granted is forgotten once a sync works.
    @Test func aSyncThatWorksForgetsARefusalGoogleSaidWasGranted() async throws {
        let failing = Failing(error: GmailRefusals.scopeMissing)
        let mail = MailModel(store: try MailStore.inMemory(), syncer: failing)
        await mail.refresh()
        await mail.grantGmailAccess(googleListedTheScope: true) { true }
        #expect(mail.gmailRefusesDespiteGrant)

        failing.error = nil
        await mail.refresh()
        #expect(mail.syncError == nil)
        #expect(!mail.gmailRefusesDespiteGrant)
    }

    /// After a sheet that granted the scope, a sync Gmail still refuses keeps the usual message and the button;
    /// a request Google refused runs no sync.
    @Test func aGrantFromTheSheetKeepsTheButtonAndARefusedRequestRunsNoSync() async throws {
        let failing = Failing(error: GmailRefusals.scopeMissing)
        let mail = MailModel(store: try MailStore.inMemory(), syncer: failing)
        await mail.refresh()

        await mail.grantGmailAccess(googleListedTheScope: false) { true }
        #expect(failing.syncs == 2)
        #expect(!mail.gmailRefusesDespiteGrant)
        #expect(mail.offersGmailAccess)
        #expect(mail.syncError?.contains("wasn't given access to Gmail") == true)

        await mail.grantGmailAccess(googleListedTheScope: true) { false }
        #expect(failing.syncs == 2)
        #expect(mail.offersGmailAccess)
    }

    /// Every other refusal names its status and reason, in words: never a bare status.
    @Test func otherRefusalsNameTheirStatusAndReason() {
        let policy = MailModel.message(for: GmailError.http(status: 403, reason: GmailErrorReason(
            reason: "domainPolicy", status: "PERMISSION_DENIED")))
        #expect(policy == "Gmail refused the request. Gmail answered 403, domainPolicy, PERMISSION_DENIED.")
        let bare = MailModel.message(for: GmailError.http(status: 403))
        #expect(bare == "Gmail refused the request. Gmail answered 403, with no reason given.")
        let limited = MailModel.message(for: GmailError.http(status: 403, reason: GmailErrorReason(
            reason: "rateLimitExceeded")))
        #expect(limited.contains("limiting requests") && limited.contains("rateLimitExceeded"))
    }

    /// Criterion 4: what a report carries of the last failure: type, status and codes. Cleared by a sync that works.
    @Test func theLastFailureReadsAsCodesUntilASyncWorks() async throws {
        let failing = Failing(error: GmailRefusals.apiDisabled)
        let mail = MailModel(store: try MailStore.inMemory(), syncer: failing)
        await mail.refresh()
        #expect(mail.lastFailureDiagnostic
            == "GmailError.http status=403 reason=accessNotConfigured, PERMISSION_DENIED, SERVICE_DISABLED")
        failing.error = nil
        await mail.refresh()
        #expect(mail.lastFailureDiagnostic == nil)
        #expect(MailModel.diagnostic(for: URLError(.notConnectedToInternet)) == "URLError code=-1009")
        #expect(MailModel.diagnostic(for: GmailError.notFound) == "GmailError.notFound")
    }
}
