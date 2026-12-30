import Foundation
import ImageIO
import PillarSync
import UniformTypeIdentifiers

/// Asks a company's own site for its icon (decision 0106): two well-known paths at one host, and where a main domain has none
/// there, the icon that its home page names (decision 0161).
/// `hosts(for:)` says which hosts stand for a sender's domain, and in what order (decisions 0109 and 0131). The requests are those of a mail's images (`RemoteImageFetcher`, decision 0069), with no cookie, credential or
/// `Referer` and a `User-Agent` that doesn't name the app, under tighter limits. The transport is `URLSession` in the
/// app, and a fake in tests and the fake-data mode.
///
/// It also fetches the logo file a company's record names (decision 0135), with the same requests and redirect rule.
public struct DomainIconFetcher: Sendable {
    /// The longest one request may take, start to end.
    static let timeLimit: TimeInterval = 10
    /// The most bytes read of one answer.
    static let byteLimit = 1024 * 1024
    private static let redirectLimit = 3
    /// The most bytes of an address a site gives, as many web servers have it for a request's first line. A page's own
    /// address counts for each icon it names.
    private static let addressLimit = 8_192
    /// The most bytes of the host in such an address, as written, with any name, password and port. `URL` turns a host in
    /// another script into ASCII in time by the square of its length. DNS's 253 bytes fit, also with each escaped (`%61`).
    private static let hostLimit = 800
    /// The most hosts asked for one domain, counted up to and including its main domain.
    private static let levelLimit = 5
    /// Asked in this order, the second only if the first gives no usable image.
    private static let paths = ["/apple-touch-icon.png", "/favicon.ico"]

    /// The app's own, which hands redirects back for `redirect(_:from:mainDomain:)` to judge.
    public static let live = DomainIconFetcher(
        transport: sessionTransport(byteLimit: byteLimit),
        logoTransport: sessionTransport(byteLimit: CompanyLogoFile.byteLimit, takesGzip: true))

    private static func sessionTransport(byteLimit: Int, takesGzip: Bool = false) -> RemoteImageFetcher.SessionTransport {
        RemoteImageFetcher.SessionTransport(
            configuration: RemoteImageFetcher.configuration(timeLimit: timeLimit), byteLimit: byteLimit,
            followsRedirects: false, takesGzip: takesGzip)
    }

    private let transport: any RemoteImageTransport
    /// The same for logos, with their smaller limit.
    private let logoTransport: any RemoteImageTransport
    /// The hosts never asked. With no list, no domain is.
    private let trackers: TrackerHosts?
    /// Gives the list that tells a main domain. With no list, no domain is asked. A function, since the app's list is
    /// read only once a domain is looked up.
    private let suffixes: @Sendable () -> PublicSuffixList?

    /// Logos are asked for over `transport` too if no `logoTransport` is given.
    init(transport: any RemoteImageTransport, logoTransport: (any RemoteImageTransport)? = nil,
         trackers: TrackerHosts? = try? .bundled(),
         suffixes: @escaping @Sendable () -> PublicSuffixList? = { .bundled }) {
        self.transport = transport
        self.logoTransport = logoTransport ?? transport
        self.trackers = trackers
        self.suffixes = suffixes
    }

    #if DEBUG
    /// For the fake-data mode and the app's tests: asks over `transport`, with the lists the app ships.
    public init(transport: any RemoteImageTransport) {
        self.init(transport: transport, logoTransport: nil)
    }
    #endif

    /// The network or the site failed, so the host hasn't answered yet.
    enum NoAnswer: Error {
        /// The phone has no connection to ask over.
        case offline
        /// DNS gave no address for the host. A network whose DNS doesn't work gives the same error.
        case notFound
        case failed
        /// The site gave its home page. An icon the page names failed, and none it names gave a picture.
        case namedIconFailed
    }

    /// The hosts to ask for the icon of mail from `domain`, as `EmailAddress.domain` gives it, in order (decision 0131):
    /// the company's main domain, then the domain itself and each parent below the main domain, or the top `levelLimit`
    /// of them all. A tracker's host is left out. Empty for a suffix many owners share, and for anything that isn't a
    /// public host name. The first call reads the Public Suffix List, so call it off the main thread.
    func hosts(for domain: String) -> [String] {
        guard PublicSuffixList.ascii(domain) == domain, let main = suffixes()?.mainDomain(of: domain), mayAsk(main)
        else { return [] }
        let labels = domain.split(separator: "."), top = main.split(separator: ".").count
        return [main] + (top + 1..<top + Self.levelLimit).reversed().filter { $0 <= labels.count }
            .map { labels.suffix($0).joined(separator: ".") }.filter(mayAsk)
    }

    /// The one host that may be asked for mail from `domain` before any of its mail is opened (decision 0157): the company's
    /// main domain, or none when that is a name under a suffix from the Public Suffix List's private section. Call it as
    /// `hosts(for:)` is.
    func hostBeforeAnOpen(for domain: String) -> String? {
        guard let main = hosts(for: domain).first, suffixes()?.isUnderPrivateSuffix(main) == false else { return nil }
        return main
    }

    /// Whether `host` is a public host name that isn't a tracker's. It comes from a mail's header, so anything else in
    /// it, such as a port, a path or an IP address, means no request.
    private func mayAsk(_ host: String) -> Bool {
        guard let trackers, PublicSuffixList.ascii(host) == host, !trackers.contains(host: host) else { return false }
        let labels = host.split(separator: ".")
        // No top-level domain starts with a digit, and the last part of an IP address always does, in hex too (`0x1`).
        return labels.count > 1 && labels.last?.first?.isLetter == true
    }

    /// The icon `host` gives at the two paths, as `DomainIconImage` keeps it, or nil when it has none. Throws when that isn't
    /// known: `NoAnswer`, or an error of the system's own, such as a proxy's refusal; and `CancellationError` when cancelled.
    /// Any of them ends it with no further request, and so does an error `beforeRequest` throws. That is called right before
    /// each request, redirects included.
    func icon(for host: String, beforeRequest: () throws -> Void = {}) async throws -> Data? {
        guard mayAsk(host), let trackers, let mainDomain = suffixes()?.mainDomain(of: host) else { return nil }
        for path in Self.paths {
            guard let url = Self.url(path, at: host) else { continue }
            // At the second path, the host has answered.
            if let body = try await body(at: url, over: transport, limit: Self.byteLimit, mainDomain: mainDomain,
                                         answered: path == Self.paths[0] ? [] : [host], trackers: trackers,
                                         beforeRequest: beforeRequest),
               let icon = await DomainIconImage.decoded(from: body) {
                return icon
            }
        }
        return nil
    }

    private static func url(_ path: String, at host: String) -> URL? { URL(string: "https://\(host)\(path)") }

    /// An icon that a home page names.
    struct NamedIcon {
        /// What came of the larger size asked for before this icon.
        enum LargerSize {
            /// It is this icon, or the page's address sets no small size.
            case settled
            /// The site has none.
            case refused
            /// The network or the site failed, so there may be one.
            case unanswered
        }

        /// As `DomainIconImage` keeps it.
        let data: Data
        let largerSize: LargerSize
    }

    /// The most icons named by one page that are asked for.
    private static let namedIconLimit = 2

    /// The icon that the home page of `mainDomain` names, or nil, throwing as `icon(for:)` does. The page is
    /// untrusted: `HomePageReader` reads its start, and an icon is asked for only at the company's own hosts. The one with
    /// the most pixels an avatar can use comes first, and one that fails doesn't keep the next from being tried. One whose
    /// address sets a small size is asked for at a larger one first (decision 0179).
    /// `hasAnswered` says that the site has just answered, so exists.
    func iconNamedByHomePage(
        of mainDomain: String, hasAnswered: Bool, beforeRequest: () throws -> Void = {}
    ) async throws -> NamedIcon? {
        guard mayAsk(mainDomain), let trackers, suffixes()?.mainDomain(of: mainDomain) == mainDomain,
              let home = Self.url("/", at: mainDomain) else { return nil }
        let page = try await answer(
            at: home, accept: "text/html", over: transport, mainDomain: mainDomain,
            answered: hasAnswered ? [mainDomain] : [], trackers: trackers, beforeRequest: beforeRequest
        ) { response, url, body in
            Self.isHTML(response) ? (url: url, icons: try await icons(in: body, declared: response.expectedContentLength)) : nil
        }
        guard let page else { return nil }
        // Neither path is asked for again, nor the page as if it were an icon.
        let known = Self.paths.compactMap { Self.url($0, at: mainDomain) } + [home, page.url]
        var named: [URL] = []
        for icon in page.icons where named.count < Self.namedIconLimit {
            guard let url = companyURL(icon.address, from: page.url, mainDomain: mainDomain),
                  RemoteImages.allows(url, trackers: trackers), url.pathExtension.lowercased() != "svg",
                  !known.contains(url), !named.contains(url) else { continue }
            named.append(url)
        }
        var hasFailed = false, asked = Set(known), largerSize = NamedIcon.LargerSize.settled
        for url in named {
            for address in [Self.atLargerSize(url), url].compactMap(\.self) where asked.insert(address).inserted {
                do {
                    if let body = try await body(at: address, over: transport, limit: Self.byteLimit, mainDomain: mainDomain,
                                                 answered: [mainDomain, Self.host(page.url)], isNamedBySite: true,
                                                 trackers: trackers, beforeRequest: beforeRequest),
                       let icon = await DomainIconImage.decoded(from: body) {
                        return NamedIcon(data: icon, largerSize: largerSize)
                    }
                    if address != url, largerSize == .settled { largerSize = .refused }
                } catch NoAnswer.failed {
                    if address != url { largerSize = .unanswered }
                    // The site never gave the larger address out, so only its own says whether the icon can be had. If both
                    // are the same, the page named it.
                    if named.contains(address) { hasFailed = true }
                }
            }
        }
        if hasFailed { throw NoAnswer.namedIconFailed }
        return nil
    }

    /// The width and height asked for in place of a smaller one. Shops commonly have an icon at this size, and it is enough for
    /// `DomainIconImage.keptSide`.
    private static let largerSide = 180
    /// What names a width or a height in a query, in lower case only.
    private static let sideNames: Set<Substring> = ["width", "height", "w", "h"]

    /// `url` with each width and height in its query that is under `largerSide` raised to that, and nothing else changed. Nil if
    /// it has none, so for any that isn't a whole number from 1, in digits alone.
    static func atLargerSize(_ url: URL) -> URL? {
        let address = url.absoluteString
        guard let mark = address.firstIndex(of: "?") else { return nil }
        let start = address.index(after: mark)
        var isLarger = false
        let query = address[start...].split(separator: "&", omittingEmptySubsequences: false).map { part -> Substring in
            let pair = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2, sideNames.contains(pair[0]), pair[1].utf8.allSatisfy({ (0x30...0x39).contains($0) }),
                  let side = Int(pair[1]), 1..<largerSide ~= side else { return part }
            isLarger = true
            return "\(pair[0])=\(largerSide)"
        }
        return isLarger ? URL(string: address[..<start] + query.joined(separator: "&")) : nil
    }

    private static func isHTML(_ response: HTTPURLResponse) -> Bool {
        let type = (response.value(forHTTPHeaderField: "Content-Type") ?? "").prefix { $0 != ";" }
        return type.trimmingCharacters(in: .whitespaces).lowercased() == "text/html"
    }

    /// The icons the page in `body` names, the most useful first. It stops reading once the reader is done, which ends the
    /// request.
    private func icons(
        in body: AsyncThrowingStream<Data, any Error>, declared: Int64
    ) async throws -> [HomePageReader.Icon] {
        var reader = HomePageReader(), count = 0
        do {
            for try await chunk in body {
                reader.read(chunk)
                count += chunk.count
                if reader.isDone { break }
            }
            try Task.checkCancellation()
            // A page cut short may name its icon in the part that didn't come.
            if !reader.isDone, count < declared { throw NoAnswer.failed }
        } catch RemoteImageFetcher.Failure.tooLarge {
            // The bytes within the transport's own limit, which is above the reader's, have come.
        }
        try Task.checkCancellation()
        // By place too, since the sort needn't keep the page's order.
        return reader.icons.enumerated()
            .sorted { ($1.element.useful, $0.offset) < ($0.element.useful, $1.offset) }.map(\.element)
    }

    /// The logo at `url`, which a company's record names, as `CompanyLogoFile` draws it. Nil when it is no logo the app
    /// can show, and with no request when `url` isn't https at a public host name on the usual port, or its host is a
    /// tracker's. Throws as `icon(for:)` does.
    ///
    /// The URL comes from a record any domain can publish, so it could name a device on the phone's own network. Its
    /// top-level domain must therefore be a listed one. An icon's host needs no such check: Gmail has found it in DNS.
    func logo(at url: URL, beforeRequest: () throws -> Void = {}) async throws -> Data? {
        guard url.scheme?.lowercased() == "https", url.port == nil, url.user == nil, url.password == nil,
              let host = url.host()?.lowercased(), mayAsk(host), let trackers, let suffixes = suffixes(),
              suffixes.isInPublicDNS(host) else { return nil }
        // A storage service's host can be a public suffix itself, with no main domain. It may not redirect.
        let body = try await body(
            at: url, over: logoTransport, limit: CompanyLogoFile.byteLimit,
            mainDomain: suffixes.mainDomain(of: host) ?? host, answered: [], trackers: trackers,
            beforeRequest: beforeRequest)
        guard let body else { return nil }
        return await DomainIconImage.decoded(from: body) { CompanyLogoFile($0)?.image().flatMap(DomainIconImage.png(of:)) }
    }

    private static func host(_ url: URL) -> String { url.host()?.lowercased() ?? "" }

    /// The body of a 200 answer from `url`, or from where it redirects to; nil for any other answer, and for one of more
    /// than `limit` bytes. The rest is as `answer(at:)` has it.
    private func body(
        at url: URL, over transport: any RemoteImageTransport, limit: Int, mainDomain: String,
        answered: Set<String>, isNamedBySite: Bool = false, trackers: TrackerHosts, beforeRequest: () throws -> Void
    ) async throws -> Data? {
        try await answer(
            at: url, over: transport, mainDomain: mainDomain, answered: answered, isNamedBySite: isNamedBySite,
            trackers: trackers, beforeRequest: beforeRequest
        ) { response, _, body in
            try await read(body, declared: response.expectedContentLength, limit: limit)
        }
    }

    /// What `read` makes of a 200 answer from `url`, or from where it redirects to, which `read` is told; nil for any other
    /// answer. `answered` are the hosts that have answered already, so exist. `isNamedBySite` says that one of them named
    /// `url`, as a redirect does. `accept` replaces the type asked for, which is an image.
    private func answer<Answer>(
        at url: URL, accept: String? = nil, over transport: any RemoteImageTransport, mainDomain: String,
        answered: Set<String>, isNamedBySite: Bool = false, trackers: TrackerHosts, beforeRequest: () throws -> Void,
        read: (HTTPURLResponse, URL, AsyncThrowingStream<Data, any Error>) async throws -> Answer?
    ) async throws -> Answer? {
        var url = url, answered = answered
        for redirects in 0...Self.redirectLimit {
            try Task.checkCancellation()
            try beforeRequest()
            do {
                var request = RemoteImageFetcher.request(for: url, timeLimit: Self.timeLimit)
                if let accept { request.setValue(accept, forHTTPHeaderField: "Accept") }
                let (response, body) = try await transport.open(request, trackers: trackers)
                guard let http = response as? HTTPURLResponse else { return nil }
                switch http.statusCode {
                case 200:
                    return try await read(http, url, body)
                case 301, 302, 303, 307, 308:
                    guard let location = http.value(forHTTPHeaderField: "Location"),
                          let next = companyURL(location, from: url, mainDomain: mainDomain),
                          RemoteImages.allows(next, trackers: trackers) else { return nil }
                    answered.insert(Self.host(url))
                    url = next
                case 500...599:
                    throw NoAnswer.failed
                default:
                    return nil
                }
            } catch let error as URLError {
                // The transport also cancels a request itself, to refuse a site's request for a password. That is an
                // answer: no icon.
                if error.code == .cancelled { try Task.checkCancellation() }
                switch error.code {
                case .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff, .callIsActive:
                    throw NoAnswer.offline
                case .cannotFindHost:
                    // Only the first request to a host can tell: after an answer from it, the network failed.
                    if answered.contains(Self.host(url)) { throw NoAnswer.failed }
                    guard redirects > 0 || isNamedBySite else { throw NoAnswer.notFound }
                    // The host that led here has just answered, so the network works and this one doesn't exist
                    // (decision 0124).
                    return nil
                case let code where Self.networkFailures.contains(code):
                    throw NoAnswer.failed
                default:
                    return nil
                }
            } catch RemoteImageFetcher.Failure.proxyAuthentication {
                // The network's proxy refused, so the site was never reached.
                throw NoAnswer.failed
            } catch is RemoteImageFetcher.Failure {
                return nil
            }
        }
        return nil
    }

    private func read(
        _ body: AsyncThrowingStream<Data, any Error>, declared: Int64, limit: Int
    ) async throws -> Data? {
        guard declared <= limit else { return nil }
        var data = Data()
        for try await chunk in body {
            guard data.count + chunk.count <= limit else { return nil }
            data.append(chunk)
        }
        // A cancelled stream ends as a finished one does.
        try Task.checkCancellation()
        // Fewer bytes than declared, which is -1 if nothing was or the body came gzipped: cut short on the way, so not what the
        // site has to give.
        guard data.count >= declared else { throw NoAnswer.failed }
        return data
    }

    /// Where `address` leads, from a redirect or a page at `url`: only to https, at a host with the same main domain. Nil for
    /// anywhere else. Two addresses of one request give the same URL: the scheme and host in lower case, with no port,
    /// fragment, `.` or `..`.
    private func companyURL(_ address: String, from url: URL, mainDomain: String) -> URL? {
        guard address.utf8.count <= Self.addressLimit, Self.hostBytes(of: address) <= Self.hostLimit,
              let next = URL(string: address, relativeTo: url)?.absoluteURL.standardized,
              next.scheme?.lowercased() == "https", next.user == nil, next.password == nil,
              next.port == nil || next.port == 443,
              let host = next.host(percentEncoded: false).flatMap(PublicSuffixList.ascii),
              suffixes()?.mainDomain(of: host) == mainDomain,
              var parts = URLComponents(url: next, resolvingAgainstBaseURL: false) else { return nil }
        (parts.scheme, parts.host, parts.port, parts.fragment) = ("https", host, nil, nil)
        if parts.percentEncodedPath.isEmpty { parts.percentEncodedPath = "/" }
        return parts.url
    }

    /// The bytes between `//` and the next `/`, `?` or `#`. None if `address` has no host, as a path that holds `//` hasn't.
    private static func hostBytes(of address: String) -> Int {
        let ends = "/?#".utf8, rest = address.utf8.drop { !ends.contains($0) }
        let start = address.utf8.prefix(upTo: rest.startIndex).last ?? UInt8(ascii: ":")
        guard start == UInt8(ascii: ":"), rest.starts(with: "//".utf8) else { return 0 }
        return rest.dropFirst(2).prefix { !ends.contains($0) }.count
    }

    /// The other errors that mean the site wasn't reached or didn't finish. Any left is the site's answer: it has no
    /// icon to give. A failed TLS handshake or a bad certificate is here too, since a network's sign-in page causes both.
    private static let networkFailures: Set<URLError.Code> = [
        .timedOut, .dnsLookupFailed, .cannotConnectToHost, .networkConnectionLost,
        .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasUnknownRoot,
        .serverCertificateHasBadDate, .serverCertificateNotYetValid,
    ]
}

/// Turns what a site sent into the icon the app keeps. A small file can cost far more to read than its size, so only the
/// parts `DomainIconFile` rebuilt are decoded, and only one file is at a time (decision 0106).
enum DomainIconImage {
    /// The longest side of what is kept.
    static let keptSide = 120

    /// A thread of its own, one decode at a time: a slow one holds up other icons only, and none of Swift's own threads.
    private static let queue = DispatchQueue(label: "dev.kylejs.pillar.domain-icons", qos: .utility)

    /// `png(from:)`, or what a test gives for it, off the caller's thread and after any decode already asked for.
    static func decoded(from data: Data, by decode: @escaping @Sendable (Data) -> Data? = png) async -> Data? {
        await withCheckedContinuation { decoded in
            queue.async { decoded.resume(returning: autoreleasepool { decode(data) }) }
        }
    }

    /// The width and height of `data`'s image, read from its header.
    static func size(of data: Data) -> (width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else { return nil }
        return (width, height)
    }

    /// `data`'s largest image as a PNG of at most 120 pixels a side. Nil unless it is one `DomainIconFile` takes and it
    /// decodes whole.
    static func png(from data: Data) -> Data? {
        guard let file = DomainIconFile(rebuilding: data),
              let source = CGImageSourceCreateWithData(file.data as CFData, nil),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              // Nothing is decoded until an image is drawn.
              let whole = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let image = isGrey16(whole) ? scaled(whole) : CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: min(keptSide, file.longerSide),
              ] as CFDictionary) else { return nil }
        return png(of: image)
    }

    /// `image` as a PNG file.
    static func png(of image: CGImage) -> Data? {
        let png = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(png, UTType.png.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? png as Data : nil
    }

    private static func isGrey16(_ image: CGImage) -> Bool {
        image.bitsPerComponent == 16 && image.colorSpace?.model == .monochrome
    }

    /// `image` in 8-bit colour, at most `keptSide` pixels a side. For 16-bit grey, since the system's thumbnail of one
    /// with transparency is blank, and can't be written as a PNG, unless its width is a multiple of 4.
    private static func scaled(_ image: CGImage) -> CGImage? {
        let scale = min(1, Double(keptSide) / Double(max(image.width, image.height)))
        let width = Int((Double(image.width) * scale).rounded()), height = Int((Double(image.height) * scale).rounded())
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }
}
