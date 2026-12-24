import Foundation
import PillarStore
import PillarSync
import SwiftUI
import Testing
@testable import Pillar

/// PILLAR-97: what the inbox says, offers and reports when Gmail refuses the sync. Reasons are Gmail's codes; no
/// text of Gmail's reaches the inbox or a report.
@MainActor
struct SyncFailureTests {
    static let apiDisabled = GmailError.http(status: 403, reason: GmailErrorReason(
        reason: "accessNotConfigured", status: "PERMISSION_DENIED", details: ["SERVICE_DISABLED"]))
    static let scopeMissing = GmailError.http(status: 403, reason: GmailErrorReason(
        reason: "insufficientPermissions", status: "PERMISSION_DENIED", details: ["ACCESS_TOKEN_SCOPE_INSUFFICIENT"]))

    private func failedModel(_ error: any Error & Sendable) async throws -> MailModel {
        let mail = MailModel(store: try MailStore.inMemory(), syncer: ScriptedSyncer { throw error })
        await mail.refresh()
        return mail
    }

    /// Criterion 2, the disabled API: the inbox names the owner's setup step and Gmail's status and codes, and
    /// offers no access button, which couldn't help.
    @Test func aDisabledGmailAPIReadsAsTheProjectsSetupStep() async throws {
        let mail = try await failedModel(Self.apiDisabled)
        guard case .failed(let message) = mail.content else {
            Issue.record("expected the failed state, got \(mail.content)")
            return
        }
        #expect(message.contains("Gmail API isn't enabled"))
        #expect(message.contains("Google Cloud"))
        #expect(message.contains("403, accessNotConfigured, PERMISSION_DENIED, SERVICE_DISABLED"))
        #expect(mail.failureTitle == "Gmail API Not Enabled")
        #expect(!mail.needsGmailAccess)
        try render(InboxView(mail: mail, onGrantAccess: {}))
    }

    /// Criterion 2, the missing scope, as Gmail reports it: Pillar wasn't given access, with the button that asks
    /// Google again.
    @Test func aMissingScopeFromGmailOffersToAskGoogleAgain() async throws {
        let mail = try await failedModel(Self.scopeMissing)
        guard case .failed(let message) = mail.content else {
            Issue.record("expected the failed state, got \(mail.content)")
            return
        }
        #expect(message.contains("wasn't given access to Gmail"))
        #expect(message.contains("insufficientPermissions"))
        #expect(mail.failureTitle == "Gmail Access Needed")
        #expect(mail.needsGmailAccess)
        try render(InboxView(mail: mail, onGrantAccess: {}))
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

    /// Over cached mail the note carries the missing-access message, and the access button with it.
    @Test func aMissingScopeOverCachedMailKeepsTheMailAndTheButton() async throws {
        let store = try MailStore.inMemory()
        try store.apply(SyncBatch(historyID: "100"))
        let mail = MailModel(store: store, syncer: ScriptedSyncer { throw AccessTokenError.missingGmailAccess })
        await mail.refresh()
        #expect(mail.content == .empty)
        #expect(mail.syncNote?.contains("wasn't given access to Gmail") == true)
        #expect(mail.needsGmailAccess)
        try render(InboxView(mail: mail, onGrantAccess: {}))
    }

    /// Gmail says the scope is missing while Google lists it, so Google's add-scopes flow answers "already granted"
    /// with no sheet. The button runs one sync; when Gmail refuses it the same way, the inbox says so, points at
    /// signing out and in, and stops offering the button that can't help.
    @Test func aRefusalGoogleSaysIsGrantedPointsAtSigningOutAndIn() async throws {
        let failing = Failing(error: Self.scopeMissing)
        let mail = MailModel(store: try MailStore.inMemory(), syncer: failing)
        await mail.refresh()
        #expect(mail.offersGmailAccess)

        var requests = 0
        await mail.grantGmailAccess(googleListedTheScope: true) { requests += 1; return true }
        #expect(requests == 1)
        #expect(failing.syncs == 2)
        guard case .failed(let message) = mail.content else {
            Issue.record("expected the failed state, got \(mail.content)")
            return
        }
        #expect(message.contains("Google says Pillar has access to Gmail, but Gmail still refuses it"))
        #expect(message.contains("Sign out"))
        #expect(message.contains("403, insufficientPermissions"))
        #expect(mail.needsGmailAccess)
        #expect(!mail.offersGmailAccess)
        try render(InboxView(mail: mail, onGrantAccess: {}))

        // A sync that works clears it.
        failing.error = nil
        await mail.refresh()
        #expect(mail.syncError == nil)
        #expect(!mail.gmailRefusesDespiteGrant)
    }

    /// After a sheet that granted the scope, a sync Gmail still refuses keeps the usual message and the button;
    /// a request Google refused runs no sync.
    @Test func aGrantFromTheSheetKeepsTheButtonAndARefusedRequestRunsNoSync() async throws {
        let failing = Failing(error: Self.scopeMissing)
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
        let failing = Failing(error: Self.apiDisabled)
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
    // The whole chain, on the app's fake Gmail refusing as a project without the Gmail API does, is the UI test
    // `InboxTests.testADisabledGmailAPISaysSo`: the fake Gmail server is one per process, so a unit test here
    // would race the others that use it.
}

/// A syncer that fails with `error` while it is set, and succeeds once it is nil.
private final class Failing: MailSyncing, @unchecked Sendable {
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
