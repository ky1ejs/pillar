import Bugger
import Foundation

/// Bugger, set up to send each report to the mail service's `POST /v1/reports` (docs/service.md, "Bug reports").
///
/// Reports are anonymous: Bugger's defaults name no reporter and no device identifier, and nothing here opts in.
/// Speech input is off (no engine is passed, so Bugger asks for no microphone or speech recognition) and so is the
/// photo library, so a report holds only the typed text, the app's own screenshot and Bugger's device details
/// (OS, model, app version).
enum BugReporting {
    /// The path the service takes reports on.
    static let path = "/v1/reports"
    /// The header the service requires so a web page can't post a report (docs/service.md, "The request Bugger sends").
    static let clientHeader = ["X-Pillar-Client": "bugger"]

    static func reportsURL(base: URL) -> URL {
        base.appending(path: path)
    }

    /// Bugger for the service at `base`. `session` is only for tests and Debug builds that stub the service.
    static func makeBugger(base: URL, session: URLSession = .shared) -> Bugger {
        Bugger(
            deviceInfoProvider: DefaultDeviceInfoProvider(),
            screenshotProvider: nil,
            packer: JSONReportPacker(),
            submitter: HTTPReportSubmitter(url: reportsURL(base: base), session: session, headers: clientHeader)
        )
    }

    /// Bugger for this launch, or nil when there is nowhere to send reports: a build with no service URL set
    /// (`AppConfig`), where reporting stays off. In Debug builds, a launch on fakes sends to `StubReportService`.
    @MainActor
    static func make(arguments: [String], info: [String: Any], environment: [String: String]) -> Bugger? {
        #if DEBUG
        if AppEnvironment.value(of: AppEnvironment.fakeAuthArgument, in: arguments) != nil
            || AppEnvironment.isTestHost(environment) {
            return makeBugger(base: StubReportService.baseURL, session: StubReportService.makeSession())
        }
        #endif
        guard case .success(let config) = AppConfig.load(from: info) else { return nil }
        return makeBugger(base: config.serviceBaseURL)
    }
}
