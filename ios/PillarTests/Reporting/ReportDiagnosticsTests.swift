import Bugger
import Foundation
import MailFeature
import PillarStore
import PillarSync
import Testing
@testable import Pillar

/// PILLAR-97 criterion 4: a bug report sent while the inbox fails carries the failure's status and Gmail's reason
/// codes in its text, below what the reporter typed. No mail, no text of Gmail's.
@MainActor
struct ReportDiagnosticsTests {
    /// The `description` of the report JSON a packer makes.
    private func packedText(_ packer: any BugReportPacking, typed: String) async throws -> String {
        let bugger = Bugger(
            deviceInfoProvider: DefaultDeviceInfoProvider(), screenshotProvider: nil, packer: packer,
            submitter: NoopReportSubmitter())
        let report = try await bugger.draftReport(description: typed)
        let package = try await bugger.submit(report)
        let payload = try JSONSerialization.jsonObject(with: package.payload) as? [String: Any]
        return try #require(payload?["description"] as? String)
    }

    @Test func aReportFromAFailingInboxNamesTheReason() async throws {
        let failure = GmailError.http(status: 403, reason: GmailErrorReason(
            reason: "accessNotConfigured", status: "PERMISSION_DENIED", details: ["SERVICE_DISABLED"]))
        let mail = MailModel(store: try MailStore.inMemory(), syncer: ScriptedSyncer { throw failure })
        await mail.refresh()
        let packer = DiagnosticsPacker(base: JSONReportPacker()) {
            BugReporting.diagnostics(gmailScopeGranted: true, lastSyncFailure: mail.lastFailureDiagnostic)
        }

        let text = try await packedText(packer, typed: "The inbox shows an error")
        #expect(text == """
            The inbox shows an error

            App diagnostics (from Pillar, no mail):
            Gmail scope granted: yes
            Last sync failure: GmailError.http status=403 reason=accessNotConfigured, PERMISSION_DENIED, SERVICE_DISABLED
            """)
    }

    @Test func theDiagnosticsSayWhatIsKnown() {
        #expect(BugReporting.diagnostics(gmailScopeGranted: nil, lastSyncFailure: nil) == nil)
        #expect(BugReporting.diagnostics(gmailScopeGranted: false, lastSyncFailure: "AccessTokenError.missingGmailAccess")
            == "Gmail scope granted: no\nLast sync failure: AccessTokenError.missingGmailAccess")
        #expect(BugReporting.diagnostics(gmailScopeGranted: true, lastSyncFailure: nil)
            == "Gmail scope granted: yes\nLast sync failure: none")
    }

    @Test func nothingToAddLeavesTheTextAsTyped() async throws {
        let packer = DiagnosticsPacker(base: JSONReportPacker()) { nil }
        #expect(try await packedText(packer, typed: "Just a note") == "Just a note")
    }

    /// The service refuses typed text over its cap, so diagnostics that would pass it are left off.
    @Test func diagnosticsNeverPushTheTextPastTheServicesCap() {
        let long = String(repeating: "é", count: DiagnosticsPacker.maxText - 10)
        #expect(DiagnosticsPacker.text(long, adding: "Last sync failure: none") == long)
        #expect(DiagnosticsPacker.text("short", adding: "x").hasSuffix("\nx"))
    }
}
