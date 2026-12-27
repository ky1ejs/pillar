#if DEBUG
import Foundation
import Synchronization

/// The fake-data mode's sites: serves the icon bundled for a made-up domain, `FakeIcons/domain-icon-<domain>.png`, and
/// the logo of `FakeCompanyLogos`, and answers 404 to everything else. With `--pillar-fake-icons=unreachable`, every
/// request fails as with no network. Nothing leaves the process.
struct FakeDomainIconTransport: RemoteImageTransport {
    static let argument = "--pillar-fake-icons="
    private static let recorded = Mutex<[String]>([])

    /// Every URL asked for since launch, in order, answered or not.
    static var requests: [String] { recorded.withLock { $0 } }

    private let isReachable: Bool

    @MainActor init(arguments: [String]) {
        isReachable = AppEnvironment.value(of: Self.argument, in: arguments) != "unreachable"
    }

    func open(_ request: URLRequest, trackers: TrackerHosts) async throws
        -> (response: URLResponse, body: AsyncThrowingStream<Data, any Error>) {
        guard let url = request.url, let host = url.host() else { throw URLError(.badURL) }
        Self.recorded.withLock { $0.append(url.absoluteString) }
        guard isReachable else { throw URLError(.notConnectedToInternet) }
        let picture = url == FakeCompanyLogos.url ? Data(FakeCompanyLogos.file.utf8)
            : url.path() == "/apple-touch-icon.png"
            ? Bundle.main.url(forResource: "domain-icon-\(host)", withExtension: "png")
                .flatMap { try? Data(contentsOf: $0) }
            : nil
        guard let response = HTTPURLResponse(
            url: url, statusCode: picture == nil ? 404 : 200, httpVersion: "HTTP/1.1", headerFields: nil)
        else { throw URLError(.badServerResponse) }
        return (response, AsyncThrowingStream { body in
            if let picture { body.yield(picture) }
            body.finish()
        })
    }
}

/// The fake-data mode's logo records: one made-up company, `tidewell.example`, publishes a logo, on a host of its own.
struct FakeCompanyLogos: CompanyLogoRecords {
    static let url = URL(string: "https://logos.tidewell-files.example/logo.svg")

    func logoURL(for mainDomain: String) async throws -> URL? { mainDomain == "tidewell.example" ? Self.url : nil }

    /// Two waves under a sun, on a square of its own colour.
    static let file = """
        <?xml version="1.0" encoding="UTF-8"?>
        <svg version="1.2" baseProfile="tiny-ps" xmlns="http://www.w3.org/2000/svg" viewBox="0 0 96 96">
          <title>Tidewell Kettles</title>
          <rect width="96" height="96" fill="#123c69"/>
          <path fill="#ffcf56" d="M48 18c8.3 0 15 6.7 15 15c0 8.3-6.7 15-15 15c-8.3 0-15-6.7-15-15c0-8.3 6.7-15 15-15z"/>
          <g fill="#fff">
            <path d="M0 60q12-9 24 0q12 9 24 0q12-9 24 0q12 9 24 0v8q-12 9-24 0q-12-9-24 0q-12 9-24 0q-12-9-24 0z"/>
            <path d="M0 78q12-9 24 0q12 9 24 0q12-9 24 0q12 9 24 0v18h-96z"/>
          </g>
        </svg>
        """
}
#endif
