import Foundation
import OpenAPIRuntime
import OpenAPIURLSession
import PillarSync

/// The calls the app makes to the mail service (docs/service.md).
public protocol MailServiceClient: Sendable {
    /// Hands the one-time server auth code from Google Sign-In to `POST /v1/auth/code`, for the service to
    /// exchange for its own refresh token.
    func postAuthCode(_ code: String) async throws(MailServiceError)
    /// `GET /v1/auth/status`: whether the service holds a working sign-in.
    func authStatus() async throws(MailServiceError) -> ServiceAuthStatus
    /// `PUT /v1/devices/{id}`: registers this install's APNs token (hex) for pushes. `environment` is `sandbox` or
    /// `production`. Registering the id again replaces its token.
    func registerDevice(id: String, token: String, environment: String) async throws(MailServiceError)
    /// `DELETE /v1/devices/{id}`: stops pushes to this install. Answers the same whether or not it was registered.
    func unregisterDevice(id: String) async throws(MailServiceError)
}

/// What the app reads of `GET /v1/auth/status`, the `AuthStatus` schema in api/openapi.yaml. A type of its own, so the
/// generated ones stay internal to this module (decision 0149).
public struct ServiceAuthStatus: Equatable, Sendable {
    /// A readable token is stored that Google hasn't refused.
    package var signedIn: Bool

    package init(signedIn: Bool) {
        self.signedIn = signedIn
    }
}

/// Why a call to the mail service failed.
public enum MailServiceError: LogSafeError, Equatable, Sendable {
    /// No HTTP answer: the service or the tailnet is down, or the request timed out.
    case unreachable
    /// An HTTP answer other than 2xx, or a 2xx whose body isn't what the document says. `reason` is the service's
    /// `error` field, if the body had one.
    case refused(status: Int, reason: String?)

    /// The service has seen this code within the last hour (`409 code_already_used`). It may have taken it, for
    /// example after a timed-out first post, or refused it; docs/service.md doesn't say which.
    package var isReplay: Bool {
        self == .refused(status: 409, reason: "code_already_used")
    }

    /// Whether the same code may be posted again later. Only when the service can't have asked Google
    /// about it: no answer, too many attempts (429), sign-in off (503), or a 5xx without the service's own error
    /// body, which comes from something in front of it. Any other answer means the code was refused or used up.
    package var isRetryable: Bool {
        switch self {
        case .unreachable: true
        case .refused(let status, let reason):
            status == 429 || status == 503 || (status >= 500 && reason == nil)
        }
    }
}

/// The mail service over HTTP, at the base URL from the app's config, through the client generated from
/// api/openapi.yaml (Generated/, written by scripts/generate-api).
public struct HTTPMailServiceClient: MailServiceClient, SnoozeService {
    /// How long a request may wait for the service with no data arriving before it counts as unreachable.
    static let defaultTimeout: TimeInterval = 20

    private let client: Client

    /// - Parameter baseURL: The service's URL. A path in it, such as `/mail` or `/mail/`, prefixes every call's path.
    public init(baseURL: URL) {
        self.init(
            baseURL: baseURL, transport: URLSessionTransport(configuration: .init(session: Self.makeSession())))
    }

    /// - Parameter transport: Sends the requests: `init(baseURL:)`'s URLSession, or a stub in tests.
    init(baseURL: URL, transport: any ClientTransport) {
        client = Client(serverURL: Self.trimmingTrailingSlash(baseURL), transport: transport)
    }

    /// The session the default transport uses: the shared session's settings with the 20 second timeout.
    static func makeSession(timeout: TimeInterval = defaultTimeout) -> URLSession {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = timeout
        return URLSession(configuration: configuration)
    }

    /// The generated client adds each path, which starts with `/`, to the base URL's path as it is, so a base URL
    /// ending in `/` would give `//v1/...`.
    private static func trimmingTrailingSlash(_ url: URL) -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: true),
              components.percentEncodedPath.hasSuffix("/")
        else { return url }
        components.percentEncodedPath = String(components.percentEncodedPath.dropLast())
        return components.url ?? url
    }

    public func postAuthCode(_ code: String) async throws(MailServiceError) {
        let output: Operations.PostAuthCode.Output
        do {
            output = try await call { try await client.postAuthCode(body: .json(.init(code: code))) }
        } catch {
            // A 2xx means the service took the code, whatever its body says; the app reads the sign-in state with
            // authStatus().
            if case .refused(let status, nil) = error, (200..<300).contains(status) { return }
            throw error
        }
        switch output {
        case .ok: return
        case .badRequest(let answer): throw refusal(400, try? answer.body.json)
        case .forbidden(let answer): throw refusal(403, try? answer.body.json)
        case .conflict(let answer): throw refusal(409, try? answer.body.json)
        case .contentTooLarge(let answer): throw refusal(413, try? answer.body.json)
        case .unsupportedMediaType(let answer): throw refusal(415, try? answer.body.json)
        case .tooManyRequests(let answer): throw refusal(429, try? answer.body.json)
        case .badGateway(let answer): throw refusal(502, try? answer.body.json)
        case .serviceUnavailable(let answer): throw refusal(503, try? answer.body.json)
        // The document lists every answer the service gives. Any other 2xx is taken, as before the generated
        // client; anything else came from something in front of the service, with no reason of its own.
        case .undocumented(let status, _):
            if (200..<300).contains(status) { return }
            throw .refused(status: status, reason: nil)
        }
    }

    public func authStatus() async throws(MailServiceError) -> ServiceAuthStatus {
        let output = try await call { try await client.getAuthStatus() }
        switch output {
        case .ok(let answer):
            switch answer.body {
            case .json(let status): return ServiceAuthStatus(signedIn: status.signedIn)
            }
        case .undocumented(let status, _):
            throw .refused(status: status, reason: nil)
        }
    }

    public func registerDevice(id: String, token: String, environment: String) async throws(MailServiceError) {
        // The token and environment are the service's to check; an unknown environment comes back as a 400.
        let body = Components.Schemas.DeviceRegistration(
            token: token, environment: .init(rawValue: environment) ?? .sandbox)
        let output = try await call { try await client.putDevice(path: .init(id: id), body: .json(body)) }
        switch output {
        case .noContent: return
        case .badRequest(let answer): throw refusal(400, try? answer.body.json)
        case .contentTooLarge(let answer): throw refusal(413, try? answer.body.json)
        case .unsupportedMediaType(let answer): throw refusal(415, try? answer.body.json)
        case .internalServerError(let answer): throw refusal(500, try? answer.body.json)
        case .serviceUnavailable(let answer): throw refusal(503, try? answer.body.json)
        case .undocumented(let status, _):
            if (200..<300).contains(status) { return }
            throw .refused(status: status, reason: nil)
        }
    }

    public func unregisterDevice(id: String) async throws(MailServiceError) {
        let output = try await call { try await client.deleteDevice(path: .init(id: id)) }
        switch output {
        case .noContent: return
        case .badRequest(let answer): throw refusal(400, try? answer.body.json)
        case .internalServerError(let answer): throw refusal(500, try? answer.body.json)
        case .serviceUnavailable(let answer): throw refusal(503, try? answer.body.json)
        case .undocumented(let status, _):
            if (200..<300).contains(status) { return }
            throw .refused(status: status, reason: nil)
        }
    }

    public func deliverSnooze(threadID: String, returnAt: Date?) async throws {
        if let returnAt {
            let output = try await call {
                try await client.putSnooze(path: .init(threadId: threadID), body: .json(.init(returnAt: returnAt)))
            }
            switch output {
            case .noContent: return
            case .badRequest(let answer): throw refusal(400, try? answer.body.json)
            case .contentTooLarge(let answer): throw refusal(413, try? answer.body.json)
            case .unsupportedMediaType(let answer): throw refusal(415, try? answer.body.json)
            case .internalServerError(let answer): throw refusal(500, try? answer.body.json)
            case .serviceUnavailable(let answer): throw refusal(503, try? answer.body.json)
            case .undocumented(let status, _): throw MailServiceError.refused(status: status, reason: nil)
            }
        } else {
            let output = try await call { try await client.deleteSnooze(path: .init(threadId: threadID)) }
            switch output {
            case .noContent: return
            case .badRequest(let answer): throw refusal(400, try? answer.body.json)
            case .internalServerError(let answer): throw refusal(500, try? answer.body.json)
            case .serviceUnavailable(let answer): throw refusal(503, try? answer.body.json)
            case .undocumented(let status, _): throw MailServiceError.refused(status: status, reason: nil)
            }
        }
    }

    public func snoozeSchedules() async throws -> SnoozeSchedules? {
        let status = try await snoozeStatus()
        return SnoozeSchedules(
            returnTimes: Dictionary(status.snoozes.map { ($0.threadId, $0.returnAt) },
                                    uniquingKeysWith: { _, last in last }),
            cancellingThreadIDs: status.cancellingThreadIds.map(Set.init))
    }

    public func hasAppliedSnooze(threadID: String, returnAt: Date) async throws -> Bool? {
        let status = try await snoozeStatus()
        guard let schedule = status.snoozes.first(where: { $0.threadId == threadID && $0.returnAt == returnAt }) else {
            return false
        }
        return schedule.applied
    }

    public func hasPendingSnoozeWork(threadID: String, cancelling: Bool) async throws -> Bool? {
        let status = try await snoozeStatus()
        if status.snoozes.contains(where: { $0.threadId == threadID }) { return true }
        // An older service omits cancellation status. Keep the local intent until it can confirm.
        return cancelling ? status.cancellingThreadIds?.contains(threadID) : false
    }

    private func snoozeStatus() async throws -> Components.Schemas.SnoozeList {
        let output = try await call { try await client.getSnoozes() }
        switch output {
        case .ok(let answer): return try answer.body.json
        case .internalServerError(let answer): throw refusal(500, try? answer.body.json)
        case .serviceUnavailable(let answer): throw refusal(503, try? answer.body.json)
        case .undocumented(let status, _): throw MailServiceError.refused(status: status, reason: nil)
        }
    }

    /// Runs one generated call. A failure with no HTTP answer is `unreachable`; one with an answer whose body
    /// couldn't be read (not JSON, or not the schema) is a refusal with that status and no reason.
    private func call<Output>(_ operation: () async throws -> Output) async throws(MailServiceError) -> Output {
        do {
            return try await operation()
        } catch let error as ClientError {
            if let response = error.response {
                throw .refused(status: response.status.code, reason: nil)
            }
            throw .unreachable
        } catch {
            throw .unreachable
        }
    }

    /// The refusal for a documented error answer, whose body is the document's `Error` schema. Each answer's
    /// generated body has one case, JSON, so reading it can't fail.
    private func refusal(_ status: Int, _ body: Components.Schemas._Error?) -> MailServiceError {
        .refused(status: status, reason: body?.error)
    }
}
