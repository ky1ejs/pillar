#if DEBUG
import Foundation
import ImageIO
import PillarSync
import Synchronization

/// The fake-data mode's sites: serves the icons `FakeDomainIcons` has for made-up domains, the one home page that names an
/// icon, and the logos of `FakeCompanyLogos`, and answers 404 to everything else. With `--pillar-fake-icons=unreachable`,
/// every request fails as with no network. Nothing leaves the process.
public struct FakeDomainIconTransport: RemoteImageTransport {
    static let argument = "--pillar-fake-icons="
    private static let recorded = Mutex<[String]>([])

    /// Every URL asked for since launch, in order, answered or not.
    public static var requests: [String] { recorded.withLock { $0 } }

    private let isReachable: Bool

    public init(arguments: [String]) { isReachable = Self.isReachable(arguments) }

    static func isReachable(_ arguments: [String]) -> Bool {
        arguments.last { $0.hasPrefix(argument) } != argument + "unreachable"
    }

    public func open(_ request: URLRequest, trackers: TrackerHosts) async throws
        -> (response: URLResponse, body: AsyncThrowingStream<Data, any Error>) {
        guard let url = request.url, let host = url.host() else { throw URLError(.badURL) }
        Self.recorded.withLock { $0.append(url.absoluteString) }
        guard isReachable else { throw URLError(.notConnectedToInternet) }
        let isPage = url.absoluteString == Self.pageURL
        let file = isPage ? Data(Self.page.utf8)
            : url.path() == "/files/book.jpg" ? FakeDomainIcons.files[host].flatMap { Self.scaled($0, asIn: url) }
            : url.path() == "/apple-touch-icon.png" ? FakeDomainIcons.files[host]
            : FakeCompanyLogos.files[url.absoluteString].map { Data($0.utf8) }
        guard let response = HTTPURLResponse(
            url: url, statusCode: file == nil ? 404 : 200, httpVersion: "HTTP/1.1",
            headerFields: isPage ? ["Content-Type": "text/html; charset=utf-8"] : nil)
        else { throw URLError(.badServerResponse) }
        return (response, AsyncThrowingStream { body in
            if let file { body.yield(file) }
            body.finish()
        })
    }

    /// `file` as a shop's image server gives it: at most as wide as the address says.
    private static func scaled(_ file: Data, asIn url: URL) -> Data? {
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        guard let width = query?.first(where: { $0.name == "width" })?.value.flatMap(Int.init), width < 180 else { return file }
        return CGImageSourceCreateWithData(file as CFData, nil).flatMap {
            CGImageSourceCreateThumbnailAtIndex($0, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: width,
            ] as CFDictionary)
        }.flatMap(DomainIconImage.png(of:))
    }

    /// The home page of a company with no file at either usual path. It says that its JPEG is a PNG, and names it at 32
    /// pixels, as shops' pages were seen to (decisions 0161 and 0179).
    private static let pageURL = "https://quillfeather.example/"
    private static let page = """
        <!DOCTYPE html><html><head><title>Quillfeather Books</title>
        <link rel="icon" type="image/png" href="//images.quillfeather.example/files/book.jpg?crop=center&amp;height=32&amp;v=7&amp;width=32"></head></html>
        """
}

/// The fake-data mode's logo records: three made-up companies publish a logo, each at `files.example.com`. The app refuses
/// Brackenbury's for its gradient (decision 0135). With `--pillar-fake-icons=unreachable`, no record can be looked up.
public struct FakeCompanyLogos: CompanyLogoRecords {
    private let isReachable: Bool

    public init(arguments: [String] = []) { isReachable = FakeDomainIconTransport.isReachable(arguments) }

    private static let urls = [
        "tidewell.example": "https://files.example.com/tidewell/logo.svg",
        "brackenbury.example": "https://files.example.com/brackenbury/logo.svg",
        "marrowby.example": "https://files.example.com/marrowby/logo.svg",
    ]
    static let files = [
        "https://files.example.com/tidewell/logo.svg": tidewell,
        "https://files.example.com/brackenbury/logo.svg": brackenbury,
        "https://files.example.com/marrowby/logo.svg": marrowby,
    ]

    public func logoURL(for mainDomain: String) async throws -> URL? {
        guard isReachable else { throw URLError(.notConnectedToInternet) }
        return Self.urls[mainDomain].flatMap { URL(string: $0) }
    }

    /// Two waves under a sun, on a tile with cut corners that is inset from the drawing's edge and has a small mark beside it
    /// (decision 0179).
    private static let tidewell = """
        <?xml version="1.0" encoding="UTF-8"?>
        <svg version="1.2" baseProfile="tiny-ps" xmlns="http://www.w3.org/2000/svg" viewBox="0 0 96 96">
          <title>Tidewell Kettles</title>
          <path fill="#123c69" d="M17 9h62a8 8 0 0 1 8 8v62a8 8 0 0 1-8 8h-62a8 8 0 0 1-8-8v-62a8 8 0 0 1 8-8z"/>
          <path fill="#ffcf56" d="M48 20c6.6 0 12 5.4 12 12c0 6.6-5.4 12-12 12c-6.6 0-12-5.4-12-12c0-6.6 5.4-12 12-12z"/>
          <g fill="#fff">
            <path d="M20 54q7-6 14 0q7 6 14 0q7-6 14 0q7 6 14 0v6q-7 6-14 0q-7-6-14 0q-7 6-14 0q-7-6-14 0z"/>
            <path d="M20 68q7-6 14 0q7 6 14 0q7-6 14 0q7 6 14 0v6q-7 6-14 0q-7-6-14 0q-7 6-14 0q-7-6-14 0z"/>
          </g>
          <path fill="#1c1c1c" d="M89 80h6v2h-2v5h-2v-5h-2z"/>
        </svg>
        """

    /// The mallet of its website's icon, on a gradient.
    private static let brackenbury = """
        <svg version="1.2" baseProfile="tiny-ps" xmlns="http://www.w3.org/2000/svg" viewBox="0 0 90 90">
          <title>Brackenbury Tools</title>
          <defs>
            <linearGradient id="a"><stop offset="0" stop-color="#6a3fa0"/><stop offset="1" stop-color="#b03fa0"/></linearGradient>
          </defs>
          <rect width="90" height="90" fill="url(#a)"/>
          <path fill="#f4e9d0" d="M24 22h42v20h-42z"/>
          <path fill="#e0a92e" d="M41 42h8v28h-8z"/>
        </svg>
        """

    /// Three coins in a row.
    private static let marrowby = """
        <svg version="1.2" baseProfile="tiny-ps" xmlns="http://www.w3.org/2000/svg" viewBox="0 0 90 90">
          <title>Marrowby Savings</title>
          <rect width="90" height="90" fill="#e8e2d0"/>
          <path fill="#a86b12" d="M12 36h18v18h-18zM36 36h18v18h-18zM60 36h18v18h-18z"/>
        </svg>
        """
}
#endif
