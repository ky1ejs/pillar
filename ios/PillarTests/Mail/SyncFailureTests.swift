import Foundation
import MailFeature
import PillarStore
import PillarSync
import SwiftUI
import Testing
@testable import Pillar

/// PILLAR-97: what the inbox says, offers and reports when Gmail refuses the sync. Reasons are Gmail's codes; no
/// text of Gmail's reaches the inbox or a report.
@MainActor
struct SyncFailureTests {
    private func failedModel(_ error: any Error & Sendable) async throws -> MailModel {
        let mail = MailModel(store: try MailStore.inMemory(), syncer: ScriptedSyncer { throw error })
        await mail.refresh()
        return mail
    }

    /// Criterion 2, the disabled API: the inbox names the owner's setup step and Gmail's status and codes, and
    /// offers no access button, which couldn't help.
    @Test func aDisabledGmailAPIReadsAsTheProjectsSetupStep() async throws {
        let mail = try await failedModel(GmailRefusals.apiDisabled)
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
        let mail = try await failedModel(GmailRefusals.scopeMissing)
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
        let failing = Failing(error: GmailRefusals.scopeMissing)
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
        #expect(mail.content == .empty)
        #expect(mail.syncNote == nil)
    }
}
