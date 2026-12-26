import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Asks a company's own site for its icon (decision 0106): two well-known paths at the exact From domain, never a page.
/// The requests are those of a mail's images (`RemoteImageFetcher`, decision 0069), with no cookie, credential or
/// `Referer` and a `User-Agent` that doesn't name the app, under tighter limits. The transport is `URLSession` in the
/// app, and a fake in tests and the fake-data mode.
struct DomainIconFetcher: Sendable {
    /// The longest one request may take, start to end.
    static let timeLimit: TimeInterval = 10
    /// The most bytes read of one answer.
    static let byteLimit = 1024 * 1024
    private static let redirectLimit = 3
    /// Asked in this order, the second only if the first gives no usable image.
    private static let paths = ["/apple-touch-icon.png", "/favicon.ico"]

    /// The app's own, which hands redirects back for `redirect(_:from:domain:)` to judge.
    static let live = DomainIconFetcher(transport: RemoteImageFetcher.SessionTransport(
        timeLimit: timeLimit, byteLimit: byteLimit, followsRedirects: false))

    private let transport: any RemoteImageTransport
    /// The hosts never asked. With no list, no domain is.
    private let trackers: TrackerHosts?

    init(transport: any RemoteImageTransport, trackers: TrackerHosts? = try? .bundled()) {
        self.transport = transport
        self.trackers = trackers
    }

    /// The network or the site failed, so the domain hasn't answered yet.
    struct NoAnswer: Error {}

    /// Whether `domain`, as `EmailAddress.domain` gives it, is a public host name that isn't a tracker's. It comes from
    /// a mail's header, so anything else in it, such as a port, a path or an IP address, means no request.
    func mayAsk(_ domain: String) -> Bool {
        guard let trackers, TrackerHosts.isPlainHost(domain), !trackers.contains(host: domain) else { return false }
        let labels = domain.split(separator: ".")
        return labels.count > 1 && labels.last?.contains(where: \.isLetter) == true
    }

    /// The domain's icon as `DomainIconImage` keeps it, or nil when it has none. Throws `NoAnswer` when that isn't
    /// known, and `CancellationError` when cancelled; either ends it with no further request.
    func icon(for domain: String) async throws -> Data? {
        guard mayAsk(domain), let trackers else { return nil }
        for path in Self.paths {
            guard let url = URL(string: "https://\(domain)\(path)") else { continue }
            if let body = try await body(at: url, domain: domain, trackers: trackers),
               let icon = DomainIconImage.png(from: body) {
                return icon
            }
        }
        return nil
    }

    /// The body of a 200 answer from `url`, or from where it redirects to; nil for any other answer.
    private func body(at url: URL, domain: String, trackers: TrackerHosts) async throws -> Data? {
        var url = url
        for _ in 0...Self.redirectLimit {
            try Task.checkCancellation()
            do {
                let (response, body) = try await transport.open(
                    RemoteImageFetcher.request(for: url, timeLimit: Self.timeLimit), trackers: trackers)
                guard let http = response as? HTTPURLResponse else { return nil }
                switch http.statusCode {
                case 200:
                    return try await read(body, declared: http.expectedContentLength)
                case 301, 302, 303, 307, 308:
                    guard let next = Self.redirect(http, from: url, domain: domain),
                          RemoteImages.allows(next, trackers: trackers) else { return nil }
                    url = next
                case 500...599:
                    throw NoAnswer()
                default:
                    return nil
                }
            } catch let error as URLError {
                if error.code == .cancelled { throw CancellationError() }
                guard Self.networkFailures.contains(error.code) else { return nil }
                throw NoAnswer()
            } catch is RemoteImageFetcher.Failure {
                return nil
            }
        }
        return nil
    }

    private func read(_ body: AsyncThrowingStream<Data, any Error>, declared: Int64) async throws -> Data? {
        guard declared <= Self.byteLimit else { return nil }
        var data = Data()
        for try await chunk in body {
            guard data.count + chunk.count <= Self.byteLimit else { return nil }
            data.append(chunk)
        }
        // A cancelled stream ends as a finished one does.
        try Task.checkCancellation()
        return data
    }

    /// Where a redirect leads: only to https, at the domain itself or its `www.` host. Nil for anywhere else.
    private static func redirect(_ response: HTTPURLResponse, from url: URL, domain: String) -> URL? {
        guard let location = response.value(forHTTPHeaderField: "Location"),
              let next = URL(string: location, relativeTo: url)?.absoluteURL,
              next.scheme?.lowercased() == "https", next.user == nil, next.password == nil,
              next.port == nil || next.port == 443,
              let host = next.host(percentEncoded: false)?.lowercased(), host == domain || host == "www." + domain
        else { return nil }
        return next
    }

    /// The errors that mean the site wasn't reached or didn't finish. Any other, such as a bad certificate, is the
    /// site's answer: it has no icon to give.
    private static let networkFailures: Set<URLError.Code> = [
        .notConnectedToInternet, .timedOut, .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost,
        .networkConnectionLost, .dataNotAllowed, .internationalRoamingOff, .callIsActive,
    ]
}

/// Turns what a site sent into the icon the app keeps.
enum DomainIconImage {
    private static let shortestSide = 32
    /// A small file can unpack to a huge image. No site's icon is near this.
    private static let longestSide = 4096
    private static let keptSide = 120

    /// `data`'s largest image as a PNG of at most 120 pixels a side. Nil unless it decodes whole and its shorter side
    /// is at least 32 pixels. An `.ico` file holds several.
    static func png(from data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let best = (0..<CGImageSourceGetCount(source)).compactMap({ size(of: $0, in: source) })
                .max(by: { $0.shorter < $1.shorter }),
              CGImageSourceGetStatusAtIndex(source, best.index) == .statusComplete,
              let image = CGImageSourceCreateThumbnailAtIndex(source, best.index, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: min(keptSide, best.longer),
              ] as CFDictionary) else { return nil }
        let png = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(png, UTType.png.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? png as Data : nil
    }

    private static func size(of index: Int, in source: CGImageSource) -> (index: Int, shorter: Int, longer: Int)? {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              min(width, height) >= shortestSide, max(width, height) <= longestSide else { return nil }
        return (index, min(width, height), max(width, height))
    }
}
