import Foundation
import Synchronization
import Testing
@testable import Pillar

/// Answers every request with one canned response, and keeps the requests.
final class StubTransport: HTTPTransport {
    private let answer: Result<(Int, Data), URLError>
    private let sent = Mutex<[URLRequest]>([])

    init(status: Int, body: String = "") {
        answer = .success((status, Data(body.utf8)))
    }

    init(failure: URLError) {
        answer = .failure(failure)
    }

    var requests: [URLRequest] { sent.withLock { $0 } }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        sent.withLock { $0.append(request) }
        let (status, data) = try answer.get()
        return (data, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!)
    }
}

struct MailServiceClientTests {
    let base = URL(string: "https://pillar.example.com")!

    @Test func postsTheCodeAsJSON() async throws {
        let transport = StubTransport(status: 200, body: #"{"configured": true, "signed_in": true}"#)
        let client = HTTPMailServiceClient(baseURL: base, transport: transport)
        try await client.postAuthCode("4/0abc-code")

        let request = try #require(transport.requests.first)
        #expect(transport.requests.count == 1)
        #expect(request.httpMethod == "POST")
        #expect(request.url == URL(string: "https://pillar.example.com/v1/auth/code"))
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        let body = try JSONSerialization.jsonObject(with: try #require(request.httpBody)) as? [String: String]
        #expect(body == ["code": "4/0abc-code"])
    }

    @Test func keepsABasePath() async throws {
        let transport = StubTransport(status: 200)
        let client = HTTPMailServiceClient(baseURL: URL(string: "https://pillar.example.com/mail/")!, transport: transport)
        try await client.postAuthCode("code")
        #expect(transport.requests.first?.url == URL(string: "https://pillar.example.com/mail/v1/auth/code"))
    }

    @Test func refusalCarriesTheServicesReason() async {
        let transport = StubTransport(status: 400, body: #"{"error": "code_rejected"}"#)
        let client = HTTPMailServiceClient(baseURL: base, transport: transport)
        await #expect(throws: MailServiceError.refused(status: 400, reason: "code_rejected")) {
            try await client.postAuthCode("code")
        }
    }

    @Test func refusalWithoutABodyHasNoReason() async {
        let transport = StubTransport(status: 502, body: "<html>Bad Gateway</html>")
        let client = HTTPMailServiceClient(baseURL: base, transport: transport)
        await #expect(throws: MailServiceError.refused(status: 502, reason: nil)) {
            try await client.postAuthCode("code")
        }
    }

    @Test func noAnswerIsUnreachable() async {
        let transport = StubTransport(failure: URLError(.cannotConnectToHost))
        let client = HTTPMailServiceClient(baseURL: base, transport: transport)
        await #expect(throws: MailServiceError.unreachable) { try await client.postAuthCode("code") }
    }

    @Test func readsTheAuthStatus() async throws {
        let transport = StubTransport(status: 200, body: #"{"configured": true, "signed_in": false}"#)
        let client = HTTPMailServiceClient(baseURL: base, transport: transport)
        let status = try await client.authStatus()

        #expect(status == ServiceAuthStatus(configured: true, signedIn: false))
        let request = try #require(transport.requests.first)
        #expect(request.httpMethod == "GET")
        #expect(request.url == URL(string: "https://pillar.example.com/v1/auth/status"))
    }

    @Test func unreadableAuthStatusIsAnError() async {
        let client = HTTPMailServiceClient(baseURL: base, transport: StubTransport(status: 200, body: "<html>"))
        await #expect(throws: MailServiceError.refused(status: 200, reason: nil)) { try await client.authStatus() }
    }

    @Test func onlyCodeAlreadyUsedIsAReplay() {
        #expect(MailServiceError.refused(status: 409, reason: "code_already_used").isReplay)
        #expect(!MailServiceError.refused(status: 400, reason: "code_rejected").isReplay)
        #expect(!MailServiceError.unreachable.isReplay)
    }

    @Test(arguments: [
        (MailServiceError.unreachable, true),
        (.refused(status: 429, reason: "too_many_attempts"), true),
        (.refused(status: 503, reason: "not_configured"), true),
        (.refused(status: 502, reason: nil), true), // a proxy in front of a stopped service
        (.refused(status: 502, reason: "sign_in_failed"), false), // the service asked Google: the code is spent
        (.refused(status: 502, reason: "no_refresh_token"), false),
        (.refused(status: 400, reason: "code_rejected"), false),
        (.refused(status: 403, reason: "scope_refused"), false),
        (.refused(status: 409, reason: "code_already_used"), false),
    ])
    func retryability(error: MailServiceError, retryable: Bool) {
        #expect(error.isRetryable == retryable)
    }

    @Test func urlSessionTransportSendsTheRequest() async throws {
        let host = "\(UUID().uuidString.lowercased()).example.com"
        StubURLProtocol.answers.withLock { $0[host] = (201, Data("{}".utf8)) }
        defer { _ = StubURLProtocol.answers.withLock { $0.removeValue(forKey: host) } }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let client = HTTPMailServiceClient(
            baseURL: URL(string: "https://\(host)")!,
            transport: URLSessionTransport(session: URLSession(configuration: configuration))
        )
        try await client.postAuthCode("code")
    }
}

/// Answers requests through URLSession from `answers`, by host.
final class StubURLProtocol: URLProtocol {
    static let answers = Mutex<[String: (Int, Data)]>([:])

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let (status, data) = Self.answers.withLock({ $0[url.host() ?? ""] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
