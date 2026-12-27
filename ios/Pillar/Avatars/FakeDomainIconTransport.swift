#if DEBUG
import Foundation

/// The fake-data mode's sites: serves the icon bundled for a made-up domain, `FakeIcons/domain-icon-<domain>.png`, and
/// answers 404 to everything else. Nothing leaves the process.
struct FakeDomainIconTransport: RemoteImageTransport {
    func open(_ request: URLRequest, trackers: TrackerHosts) async throws
        -> (response: URLResponse, body: AsyncThrowingStream<Data, any Error>) {
        guard let url = request.url, let host = url.host() else { throw URLError(.badURL) }
        let icon = url.path() == "/apple-touch-icon.png"
            ? Bundle.main.url(forResource: "domain-icon-\(host)", withExtension: "png")
                .flatMap { try? Data(contentsOf: $0) }
            : nil
        guard let response = HTTPURLResponse(
            url: url, statusCode: icon == nil ? 404 : 200, httpVersion: "HTTP/1.1", headerFields: nil)
        else { throw URLError(.badServerResponse) }
        return (response, AsyncThrowingStream { body in
            if let icon { body.yield(icon) }
            body.finish()
        })
    }
}
#endif
