import Bugger
import Foundation
import Testing
@testable import Pillar

@MainActor
struct BugReportingTests {
    @Test func reportsGoToTheServicesReportsPath() {
        let base = URL(string: "https://pillar.example.com")!
        #expect(BugReporting.reportsURL(base: base).absoluteString == "https://pillar.example.com/v1/reports")
        // A base URL with a trailing slash gives the same path.
        let slashed = URL(string: "https://pillar.example.com/")!
        #expect(BugReporting.reportsURL(base: slashed).path == "/v1/reports")
    }

    @Test func aReportIsOnePostWithTheClientHeader() async throws {
        let stub = StubReportService.shared
        let before = stub.received.count
        let bugger = BugReporting.makeBugger(base: StubReportService.baseURL, session: StubReportService.makeSession())
        let report = try await bugger.draftReport(description: "The inbox flickers when I pull down")
        try await bugger.submit(report)

        // The stub notes the request on the main actor, a moment after it answers.
        for _ in 0..<50 where stub.received.count == before { try await Task.sleep(for: .milliseconds(100)) }
        let sent = Array(stub.received.dropFirst(before))
        #expect(sent.count == 1)
        #expect(sent.first?.method == "POST")
        #expect(sent.first?.path == "/v1/reports")
        #expect(sent.first?.clientHeader == "bugger")
        #expect(sent.first?.contentType?.hasPrefix("multipart/form-data; boundary=Bugger-") == true)
    }

    @Test func reportsStayAnonymous() async throws {
        let bugger = BugReporting.makeBugger(base: StubReportService.baseURL, session: StubReportService.makeSession())
        let report = try await bugger.draftReport(description: "x")
        #expect(report.reporter.id == "anonymous")
        #expect(report.reporter.displayName == "Anonymous")
        #expect(report.reporter.reachoutIdentifier == nil)
        #expect(report.deviceInfo.identifierForVendor == nil)
    }

    /// Bugger attaches an app's logs when it is given a log provider. Pillar gives it none (decision 0091).
    @Test func reportsCarryNoLogs() async throws {
        let bugger = BugReporting.makeBugger(base: StubReportService.baseURL, session: StubReportService.makeSession())
        let logs = try await bugger.collectLogs()
        #expect(logs == nil)
    }

    @Test func aBuildWithNoServiceURLHasNoReporting() {
        #expect(BugReporting.destination(arguments: [], info: [:], environment: [:]) == nil)
        #expect(BugReporting.make(arguments: [], info: [:], environment: [:]) == nil)
    }

    @Test func aConfiguredBuildReportsToItsServiceURL() throws {
        let info: [String: Any] = [
            AppConfig.Key.clientID: "1234-abcd.apps.googleusercontent.com",
            AppConfig.Key.urlScheme: "com.googleusercontent.apps.1234-abcd",
            AppConfig.Key.serverClientID: "5678-efgh.apps.googleusercontent.com",
            AppConfig.Key.serviceBaseURL: "https://pillar.example.com",
        ]
        let destination = BugReporting.destination(arguments: [], info: info, environment: [:])
        #expect(destination == .service(base: URL(string: "https://pillar.example.com")!))
        guard case .service(let base) = try #require(destination) else { return }
        #expect(BugReporting.reportsURL(base: base).absoluteString == "https://pillar.example.com/v1/reports")
        #expect(BugReporting.make(arguments: [], info: info, environment: [:]) != nil)
    }

    @Test func aLaunchOnFakesSendsNowhereReal() {
        let fakes = ["--pillar-fake-auth=signed-in"]
        #expect(BugReporting.destination(arguments: fakes, info: [:], environment: [:]) == .stub)
        #expect(BugReporting.make(arguments: fakes, info: [:], environment: [:]) != nil)
    }

    /// Bugger links Apple's speech, microphone and photo-library code even with those features off, and App Store
    /// Connect checks for these keys from what the binary links (ios/project.yml).
    @Test func theAppCarriesThePurposeStringsForBuggersLinkedFeatures() {
        let info = Bundle.main.infoDictionary ?? [:]
        for key in ["NSSpeechRecognitionUsageDescription", "NSMicrophoneUsageDescription",
                    "NSPhotoLibraryUsageDescription"] {
            #expect((info[key] as? String)?.isEmpty == false, "\(key) is missing")
        }
    }
}
