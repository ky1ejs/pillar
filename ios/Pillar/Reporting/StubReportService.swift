#if DEBUG
import Foundation
import Observation
import SwiftUI

/// Debug builds only: stands in for the mail service when the app runs on fakes (`--pillar-fake-auth`, or a unit
/// test host), so a report is never sent anywhere. It answers every report `200` and counts them; the UI tests read
/// the count from `StubReportLabel`.
@MainActor
@Observable
final class StubReportService {
    static let shared = StubReportService()
    /// A base URL that no network can answer.
    static let baseURL = URL(string: "https://pillar-service.example.invalid")!

    private(set) var received: [Received] = []

    struct Received: Equatable, Sendable {
        var method: String
        var path: String
        var clientHeader: String?
        var contentType: String?
    }

    /// A session whose every request ends at this stub.
    nonisolated static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubReportProtocol.self]
        return URLSession(configuration: configuration)
    }

    fileprivate func record(_ report: Received) {
        received.append(report)
    }

    /// What the label reads, for example `reports=1 POST /v1/reports client=bugger`.
    var summary: String {
        guard let last = received.last else { return "reports=0" }
        return "reports=\(received.count) \(last.method) \(last.path) client=\(last.clientHeader ?? "none")"
    }
}

final class StubReportProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let request = self.request
        let report = StubReportService.Received(
            method: request.httpMethod ?? "",
            path: request.url?.path ?? "",
            clientHeader: request.value(forHTTPHeaderField: "X-Pillar-Client"),
            contentType: request.value(forHTTPHeaderField: "Content-Type")
        )
        Task { @MainActor in StubReportService.shared.record(report) }
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)
        else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("{}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// The element the UI tests read what the stub received from. Too small and faint to see, but in the accessibility
/// tree.
struct StubReportLabel: View {
    let stub: StubReportService
    static let id = "stub-report-service"

    var body: some View {
        Text(stub.summary)
            .font(.system(size: 1))
            .foregroundStyle(.clear)
            .allowsHitTesting(false)
            .accessibilityIdentifier(Self.id)
    }
}
#endif
