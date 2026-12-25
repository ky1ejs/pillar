import Foundation
import HTTPTypes
import OpenAPIRuntime
import OpenAPIURLSession
import Synchronization
import Testing
@testable import Pillar

/// Answers every request with one canned response, and keeps the requests, in place of the generated client's
/// URLSession transport.
final class StubTransport: ClientTransport {
    struct Sent {
        var request: HTTPRequest
        var body: Data?
        var baseURL: URL
    }

    private let answer: Result<(status: Int, contentType: String?, body: Data), URLError>
    private let sent = Mutex<[Sent]>([])

    /// An answer whose body is JSON unless `contentType` says otherwise; nil sends no `Content-Type`.
    init(status: Int, body: String = "", contentType: String? = "application/json") {
        answer = .success((status, contentType, Data(body.utf8)))
    }

    init(failure: URLError) {
        answer = .failure(failure)
    }

    var requests: [Sent] { sent.withLock { $0 } }

    func send(
        _ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String
    ) async throws -> (HTTPResponse, HTTPBody?) {
        let data: Data? = if let body { try await Data(collecting: body, upTo: 1 << 20) } else { nil }
        sent.withLock { $0.append(Sent(request: request, body: data, baseURL: baseURL)) }
        let (status, contentType, answerBody) = try answer.get()
        var fields = HTTPFields()
        if let contentType { fields[.contentType] = contentType }
        return (HTTPResponse(status: .init(code: status), headerFields: fields), HTTPBody(answerBody))
    }
}

struct MailServiceClientTests {
    let base = URL(string: "https://pillar.example.com")!

    @Test func postsTheCodeAsJSON() async throws {
        let transport = StubTransport(status: 200, body: #"{"configured": true, "signed_in": true}"#)
        let client = HTTPMailServiceClient(baseURL: base, transport: transport)
        try await client.postAuthCode("4/0abc-code")

        let sent = try #require(transport.requests.first)
        #expect(transport.requests.count == 1)
        #expect(sent.request.method == .post)
        #expect(sent.baseURL == base)
        #expect(sent.request.path == "/v1/auth/code")
        // The service reads the media type and ignores the charset.
        #expect(sent.request.headerFields[.contentType] == "application/json; charset=utf-8")
        #expect(sent.request.headerFields[.accept] == "application/json")
        let body = try JSONSerialization.jsonObject(with: try #require(sent.body)) as? [String: String]
        #expect(body == ["code": "4/0abc-code"])
    }

    @Test func putsTheDeviceTokenUnderTheInstallID() async throws {
        let transport = StubTransport(status: 204, contentType: nil)
        let client = HTTPMailServiceClient(baseURL: base, transport: transport)
        let token = String(repeating: "ab", count: 32)
        try await client.registerDevice(id: "install-1", token: token, environment: "production")

        let sent = try #require(transport.requests.first)
        #expect(sent.request.method == .put)
        #expect(sent.request.path == "/v1/devices/install-1")
        let body = try JSONSerialization.jsonObject(with: try #require(sent.body)) as? [String: String]
        #expect(body == ["token": token, "environment": "production"])
    }

    @Test func putsAndDeletesSnoozeUsingTheExistingServiceContract() async throws {
        let transport = StubTransport(status: 204, contentType: nil)
        let client = HTTPMailServiceClient(baseURL: base, transport: transport)
        let returnAt = Date(timeIntervalSince1970: 1_790_000_000)
        try await client.deliverSnooze(threadID: "t1", returnAt: returnAt)
        try await client.deliverSnooze(threadID: "t1", returnAt: nil)

        #expect(transport.requests.map(\.request.method) == [.put, .delete])
        #expect(transport.requests.map(\.request.path) == ["/v1/snoozes/t1", "/v1/snoozes/t1"])
        let body = try #require(transport.requests.first?.body)
        let payload = try JSONSerialization.jsonObject(with: body) as? [String: String]
        let encodedTime = try #require(payload?["return_at"])
        #expect(ISO8601DateFormatter().date(from: encodedTime) == returnAt)
    }

    @Test func deletesTheDevice() async throws {
        let transport = StubTransport(status: 204, contentType: nil)
        let client = HTTPMailServiceClient(baseURL: base, transport: transport)
        try await client.unregisterDevice(id: "install-1")
        let sent = try #require(transport.requests.first)
        #expect(sent.request.method == .delete)
        #expect(sent.request.path == "/v1/devices/install-1")
    }

    @Test func aRefusedDeviceCallCarriesTheReasonAndNoAnswerIsUnreachable() async {
        let refused = HTTPMailServiceClient(
            baseURL: base, transport: StubTransport(status: 400, body: #"{"error": "bad_token"}"#))
        await #expect(throws: MailServiceError.refused(status: 400, reason: "bad_token")) {
            try await refused.registerDevice(id: "i", token: "zz", environment: "sandbox")
        }
        let down = HTTPMailServiceClient(baseURL: base, transport: StubTransport(failure: URLError(.cannotConnectToHost)))
        await #expect(throws: MailServiceError.unreachable) { try await down.unregisterDevice(id: "i") }
    }

    @Test func aTakenCodeNeedsNoBody() async throws {
        let client = HTTPMailServiceClient(baseURL: base, transport: StubTransport(status: 200))
        try await client.postAuthCode("code")
    }

    @Test(arguments: [
        (400, "code_rejected"),
        (403, "scope_refused"),
        (409, "code_already_used"),
        (413, "body_too_large"),
        (415, "json_required"),
        (429, "too_many_attempts"),
        (502, "sign_in_failed"),
        (503, "not_configured"),
    ])
    func refusalCarriesTheServicesReason(status: Int, reason: String) async {
        let transport = StubTransport(status: status, body: #"{"error": "\#(reason)"}"#)
        let client = HTTPMailServiceClient(baseURL: base, transport: transport)
        await #expect(throws: MailServiceError.refused(status: status, reason: reason)) {
            try await client.postAuthCode("code")
        }
    }

    @Test(arguments: [
        ("text/html", "<html>Bad Gateway</html>"), // a proxy's own page
        (nil, ""), // nothing at all
        ("application/json", "{}"), // JSON, but not the service's error
    ] as [(String?, String)])
    func aFiveHundredWithoutTheServicesBodyHasNoReason(contentType: String?, body: String) async {
        let transport = StubTransport(status: 502, body: body, contentType: contentType)
        let client = HTTPMailServiceClient(baseURL: base, transport: transport)
        await #expect(throws: MailServiceError.refused(status: 502, reason: nil)) {
            try await client.postAuthCode("code")
        }
    }

    @Test func anUndocumentedAnswerIsARefusalWithoutAReason() async {
        let transport = StubTransport(status: 404, body: "404 page not found", contentType: "text/plain")
        let client = HTTPMailServiceClient(baseURL: base, transport: transport)
        await #expect(throws: MailServiceError.refused(status: 404, reason: nil)) {
            try await client.postAuthCode("code")
        }
        await #expect(throws: MailServiceError.refused(status: 404, reason: nil)) { try await client.authStatus() }
    }

    // Decision 0044: the service may add fields to an answer later; an installed app keeps reading it.
    @Test func aRefusalWithAnExtraFieldKeepsItsReason() async {
        let transport = StubTransport(status: 409, body: #"{"error": "code_already_used", "extra": 1}"#)
        let client = HTTPMailServiceClient(baseURL: base, transport: transport)
        await #expect(throws: MailServiceError.refused(status: 409, reason: "code_already_used")) {
            try await client.postAuthCode("code")
        }
        let error = MailServiceError.refused(status: 409, reason: "code_already_used")
        #expect(error.isReplay)
    }

    @Test func anAuthStatusWithAnExtraFieldStillDecodes() async throws {
        let transport = StubTransport(status: 200, body: #"{"configured": true, "signed_in": false, "extra": {"a": [1]}}"#)
        let client = HTTPMailServiceClient(baseURL: base, transport: transport)
        let status = try await client.authStatus()
        #expect(status == ServiceAuthStatus(configured: true, signedIn: false))
    }

    @Test(arguments: [
        (#"{"snoozes":[],"cancelling_thread_ids":["fixture"]}"#, true as Bool?),
        (#"{"snoozes":[],"cancelling_thread_ids":[]}"#, false as Bool?),
        (#"{"snoozes":[]}"#, nil as Bool?),
    ])
    func readsCancellationSettlementAcrossServiceVersions(body: String, pending: Bool?) async throws {
        let transport = StubTransport(status: 200, body: body)
        let client = HTTPMailServiceClient(baseURL: base, transport: transport)
        #expect(try await client.hasPendingSnoozeWork(threadID: "fixture", cancelling: true) == pending)
        #expect(try await client.hasPendingSnoozeWork(threadID: "fixture", cancelling: false) == false)
    }

    @Test(arguments: [
        (#"{"thread_id":"fixture","return_at":"2026-12-09T07:30:00Z","applied":true}"#, true as Bool?),
        (#"{"thread_id":"fixture","return_at":"2026-12-09T07:30:00Z","applied":false}"#, false as Bool?),
        (#"{"thread_id":"fixture","return_at":"2026-12-09T07:30:00Z"}"#, nil as Bool?),
        (#"{"thread_id":"fixture","return_at":"2026-12-09T06:30:00Z","applied":true}"#, false as Bool?),
    ])
    func readsApplicationOfTheExactSchedule(entry: String, applied: Bool?) async throws {
        let transport = StubTransport(status: 200, body: "{\"snoozes\":[\(entry)]}")
        let client = HTTPMailServiceClient(baseURL: base, transport: transport)
        let returnAt = try Date("2026-12-09T07:30:00Z", strategy: .iso8601)
        #expect(try await client.hasAppliedSnooze(threadID: "fixture", returnAt: returnAt) == applied)
    }

    @Test func noAnswerIsUnreachable() async {
        let transport = StubTransport(failure: URLError(.cannotConnectToHost))
        let client = HTTPMailServiceClient(baseURL: base, transport: transport)
        await #expect(throws: MailServiceError.unreachable) { try await client.postAuthCode("code") }
        await #expect(throws: MailServiceError.unreachable) { try await client.authStatus() }
    }

    @Test func readsTheAuthStatus() async throws {
        let transport = StubTransport(status: 200, body: #"{"configured": true, "signed_in": false}"#)
        let client = HTTPMailServiceClient(baseURL: base, transport: transport)
        let status = try await client.authStatus()

        #expect(status == ServiceAuthStatus(configured: true, signedIn: false))
        let sent = try #require(transport.requests.first)
        #expect(sent.request.method == .get)
        #expect(sent.baseURL == base)
        #expect(sent.request.path == "/v1/auth/status")
        #expect(sent.request.headerFields[.accept] == "application/json")
    }

    @Test(arguments: [
        ("text/html", "<html>"),
        ("application/json", "<html>"),
        ("application/json", #"{"configured": true}"#), // a required field missing
    ])
    func unreadableAuthStatusIsAnError(contentType: String, body: String) async {
        let transport = StubTransport(status: 200, body: body, contentType: contentType)
        let client = HTTPMailServiceClient(baseURL: base, transport: transport)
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

    @Test func theDefaultSessionTimesOutAfterTwentySeconds() {
        #expect(HTTPMailServiceClient.makeSession().configuration.timeoutIntervalForRequest == 20)
    }

    /// Through the URLSession transport the app uses, to a URLProtocol stub: the URL, method and headers the
    /// service would see.
    @Test(arguments: ["", "/mail", "/mail/"])
    func urlSessionTransportSendsTheRequest(basePath: String) async throws {
        let host = "\(UUID().uuidString.lowercased()).example.com"
        StubURLProtocol.answers.withLock { $0[host] = (200, Data(#"{"configured": true, "signed_in": true}"#.utf8)) }
        defer { _ = StubURLProtocol.answers.withLock { $0.removeValue(forKey: host) } }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let client = HTTPMailServiceClient(
            baseURL: URL(string: "https://\(host)\(basePath)")!,
            transport: URLSessionTransport(configuration: .init(session: URLSession(configuration: configuration)))
        )
        try await client.postAuthCode("code")

        let request = try #require(StubURLProtocol.received.withLock { $0[host] })
        let path = basePath.hasSuffix("/") ? String(basePath.dropLast()) : basePath
        #expect(request.url == URL(string: "https://\(host)\(path)/v1/auth/code"))
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json; charset=utf-8")
    }

    /// Every path and method in api/openapi.yaml has an operation in the generated client, by its operationId,
    /// including those the app doesn't call yet.
    @Test func theGeneratedClientHasEveryOperation() {
        let ids = [
            Operations.GetHealth.id, Operations.GetAuthStatus.id, Operations.PostAuthCode.id,
            Operations.PutDevice.id, Operations.DeleteDevice.id, Operations.PostMute.id, Operations.GetNotified.id,
            Operations.PutSnooze.id, Operations.DeleteSnooze.id, Operations.GetSnoozes.id,
        ]
        #expect(ids == [
            "getHealth", "getAuthStatus", "postAuthCode", "putDevice", "deleteDevice", "postMute", "getNotified",
            "putSnooze", "deleteSnooze", "getSnoozes",
        ])
    }
}

/// Answers requests through URLSession from `answers`, by host, and keeps the last request to each host.
final class StubURLProtocol: URLProtocol {
    static let answers = Mutex<[String: (Int, Data)]>([:])
    static let received = Mutex<[String: URLRequest]>([:])

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let (status, data) = Self.answers.withLock({ $0[url.host() ?? ""] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        Self.received.withLock { $0[url.host() ?? ""] = request }
        let response = HTTPURLResponse(
            url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
