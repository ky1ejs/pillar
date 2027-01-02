import Bugger
import Foundation
import PillarAuth
#if DEBUG
import PillarRoot
#endif

/// Bugger, set up to send each report to the mail service's `POST /v1/reports` (docs/service.md, "Bug reports").
///
/// Reports are anonymous: Bugger's defaults name no reporter and no device identifier, and nothing here opts in.
/// A report holds the text the reporter typed or dictated, the app's own screenshot, any pictures they picked from
/// their photo library, and Bugger's device details (OS, model, app version). `PillarApp` turns the picker and
/// dictation on (decision 0097). Dictation is recognised on the device, and only its text is sent. Mail is blacked
/// out in the app's own screenshot, never in a picked picture. It also holds the app's log (`AppLog`, decision 0192)
/// unless the reporter leaves it out. Below the reporter's text the app adds its diagnostics (`DiagnosticsPacker`): whether
/// Google granted the Gmail scope and the last sync failure's error type, status and Gmail's reason codes, never
/// mail and never Gmail's message text.
enum BugReporting {
    /// What the app adds below the reporter's text, or nil with nothing to add.
    typealias Diagnostics = @MainActor @Sendable () -> String?

    /// The path the service takes reports on.
    static let path = "/v1/reports"
    /// The header the service requires so a web page can't post a report (docs/service.md, "The request Bugger sends").
    static let clientHeader = ["X-Pillar-Client": "bugger"]

    static func reportsURL(base: URL) -> URL {
        base.appending(path: path)
    }

    /// Bugger for the service at `base`. `session` is only for tests and Debug builds that stub the service.
    static func makeBugger(base: URL, session: URLSession = .shared, diagnostics: @escaping Diagnostics = { nil }) -> Bugger {
        Bugger(
            deviceInfoProvider: DefaultDeviceInfoProvider(),
            screenshotProvider: nil,
            logProvider: LogProvider { try AppLog.text() },
            packer: DiagnosticsPacker(base: JSONReportPacker(), diagnostics: diagnostics),
            submitter: HTTPReportSubmitter(url: reportsURL(base: base), session: session, headers: clientHeader)
        )
    }

    /// Where this launch's reports go.
    enum Destination: Equatable {
        /// The mail service at this base URL; reports go to `reportsURL(base:)`.
        case service(base: URL)
        #if DEBUG
        /// `StubReportService`, for a launch on fakes.
        case stub
        #endif
    }

    /// Where this launch's reports go, or nil when there is nowhere to send them: a build with no service URL set
    /// (`AppConfig`), where reporting stays off. In Debug builds, a launch on fakes sends to `StubReportService`.
    @MainActor
    static func destination(arguments: [String], info: [String: Any], environment: [String: String]) -> Destination? {
        #if DEBUG
        if AppEnvironment.value(of: AppEnvironment.fakeAuthArgument, in: arguments) != nil
            || AppEnvironment.isTestHost(environment) {
            return .stub
        }
        #endif
        guard case .success(let config) = AppConfig.load(from: info) else { return nil }
        return .service(base: config.serviceBaseURL)
    }

    /// Bugger for this launch's `destination`, or nil while reporting is off.
    @MainActor
    static func make(
        arguments: [String], info: [String: Any], environment: [String: String],
        diagnostics: @escaping Diagnostics = { nil }
    ) -> Bugger? {
        switch destination(arguments: arguments, info: info, environment: environment) {
        case .service(let base):
            return makeBugger(base: base, diagnostics: diagnostics)
        #if DEBUG
        case .stub:
            return makeBugger(
                base: StubReportService.baseURL, session: StubReportService.makeSession(), diagnostics: diagnostics)
        #endif
        case nil:
            return nil
        }
    }

    /// The diagnostics a report carries: whether Google granted the Gmail scope (nil: it hasn't said), and the last
    /// sync failure (`MailModel.lastFailureDiagnostic`). Nil with neither.
    static func diagnostics(gmailScopeGranted: Bool?, lastSyncFailure: String?) -> String? {
        var lines: [String] = []
        if let gmailScopeGranted { lines.append("Gmail scope granted: \(gmailScopeGranted ? "yes" : "no")") }
        lines.append("Last sync failure: \(lastSyncFailure ?? "none")")
        return gmailScopeGranted == nil && lastSyncFailure == nil ? nil : lines.joined(separator: "\n")
    }
}

/// Adds the app's diagnostics below the reporter's text as a report is packed, so the task the service files from
/// it names them. Runs when the report is sent. Leaves the text alone when the two together would pass the
/// service's cap on the typed text (docs/service.md, "Caps before buffering").
struct DiagnosticsPacker: BugReportPacking {
    /// The service's cap on the typed text.
    static let maxText = 10_000
    static let heading = "App diagnostics (from Pillar, no mail):"

    let base: any BugReportPacking
    let diagnostics: BugReporting.Diagnostics

    func pack(_ report: BugReport) async throws -> BugReportPackage {
        var report = report
        if let diagnostics = await diagnostics() {
            report.description = Self.text(report.description, adding: diagnostics)
        }
        return try await base.pack(report)
    }

    static func text(_ typed: String, adding diagnostics: String) -> String {
        let text = "\(typed)\n\n\(heading)\n\(diagnostics)"
        // Counted as the service counts: in Unicode scalars, which a character is at least one of.
        return text.unicodeScalars.count <= maxText ? text : typed
    }
}
