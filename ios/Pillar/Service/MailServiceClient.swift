import Foundation

/// The calls the app makes to the mail service (docs/service.md).
protocol MailServiceClient: Sendable {
    /// Hands the one-time server auth code from Google Sign-In to `POST /v1/auth/code`, for the service to
    /// exchange for its own refresh token.
    func postAuthCode(_ code: String) async throws(MailServiceError)
}

/// Why a call to the mail service failed.
enum MailServiceError: Error, Equatable, Sendable {
    /// No HTTP answer: the service or the tailnet is down, or the request timed out.
    case unreachable
    /// An HTTP answer other than 2xx. `reason` is the service's `error` field, if the body had one.
    case refused(status: Int, reason: String?)

    /// Whether the same code may be posted again later. Only when the service can't have asked Google
    /// about it: no answer, too many attempts (429), sign-in off (503), or a 5xx without the service's own error
    /// body, which comes from something in front of it. Any other answer means the code was refused or used up.
    var isRetryable: Bool {
        switch self {
        case .unreachable: true
        case .refused(let status, let reason):
            status == 429 || status == 503 || (status >= 500 && reason == nil)
        }
    }
}

/// Sends one HTTP request. `URLSession` in the app; a stub in tests.
protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

struct URLSessionTransport: HTTPTransport {
    var session: URLSession = .shared

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (data, http)
    }
}

/// The mail service over HTTP, at the base URL from the app's config.
struct HTTPMailServiceClient: MailServiceClient {
    var baseURL: URL
    var transport: any HTTPTransport = URLSessionTransport()
    var timeout: TimeInterval = 20

    func postAuthCode(_ code: String) async throws(MailServiceError) {
        var request = URLRequest(url: baseURL.appending(path: "v1/auth/code"), timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        // Encoding a one-field struct of a String can't fail.
        request.httpBody = try? JSONEncoder().encode(AuthCodeBody(code: code))

        let data: Data, response: HTTPURLResponse
        do {
            (data, response) = try await transport.send(request)
        } catch {
            throw .unreachable
        }
        guard (200..<300).contains(response.statusCode) else {
            let reason = (try? JSONDecoder().decode(ErrorBody.self, from: data))?.error
            throw .refused(status: response.statusCode, reason: reason)
        }
    }

    private struct AuthCodeBody: Encodable {
        var code: String
    }

    private struct ErrorBody: Decodable {
        var error: String
    }
}
