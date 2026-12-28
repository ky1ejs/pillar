import Foundation
import Synchronization
import Testing
import UIKit
import UniformTypeIdentifiers
@testable import Pillar

/// Made-up sites that answer from a closure and record every request made of them. No test reaches the network.
final class RecordingSites: RemoteImageTransport {
    struct Reply: Sendable {
        var status = 200
        var headers: [String: String] = [:]
        var chunks: [Data] = []

        static func image(_ data: Data) -> Reply { Reply(chunks: [data]) }
        static func redirect(_ location: String, status: Int = 301) -> Reply {
            Reply(status: status, headers: ["Location": location])
        }
        static let missing = Reply(status: 404)
    }

    private let answer: @Sendable (URL) async throws -> Reply
    private let recorded = Mutex<[URLRequest]>([])
    private let chunksRead = Mutex(0)

    init(_ answer: @escaping @Sendable (URL) async throws -> Reply) { self.answer = answer }

    /// Waits about `duration` for an answer that is held, even in a cancelled task, which ignores its cancellation as
    /// an answer already on its way would. A cancelled task's `Task.sleep` returns at once, so a hold that loops on
    /// `try? await Task.sleep` spins on its thread. Three such holds, after a sign-out cancelled them, took every
    /// thread of the cooperative pool on GitHub's 3-core runner, and the test that waited for the sign-out hung for good
    /// (PILLAR-339). The sleep in a task of its own, never cancelled, gives the thread back.
    static func hold(for duration: Duration) async {
        await Task.detached { try? await Task.sleep(for: duration) }.value
    }

    var requests: [URLRequest] { recorded.withLock { $0 } }
    var urls: [String] { requests.compactMap { $0.url?.absoluteString } }
    /// How many chunks of bodies were read.
    var read: Int { chunksRead.withLock { $0 } }

    func open(_ request: URLRequest, trackers: TrackerHosts) async throws
        -> (response: URLResponse, body: AsyncThrowingStream<Data, any Error>) {
        recorded.withLock { $0.append(request) }
        let url = try #require(request.url)
        let reply = try await answer(url)
        let response = try #require(HTTPURLResponse(
            url: url, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers))
        let next = Mutex(0)
        return (response, AsyncThrowingStream { [self] in
            let index = next.withLock { index in
                defer { index += 1 }
                return index
            }
            guard index < reply.chunks.count else { return nil }
            chunksRead.withLock { $0 += 1 }
            return reply.chunks[index]
        })
    }
}

/// Icons made in the tests.
enum TestIcon {
    static let color = UIColor(red: 1, green: 0, blue: 1, alpha: 1)

    /// A PNG of one colour, `width` by `height` pixels.
    static func png(_ width: Int, _ height: Int) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.preferredRange = .standard
        return UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).pngData { context in
            color.setFill()
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
    }

    /// A square image `side` pixels wide as a file of `type`; a PNG is interlaced, which takes the most memory to read.
    static func file(_ type: UTType, side: Int) throws -> Data {
        let image = try #require(UIImage(data: png(side, side))?.cgImage)
        let file = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(file, type.identifier as CFString, 1, nil))
        let interlaced = [kCGImagePropertyPNGDictionary: [kCGImagePropertyPNGInterlaceType: 1]]
        CGImageDestinationAddImage(destination, image, type == .png ? interlaced as CFDictionary : nil)
        #expect(CGImageDestinationFinalize(destination))
        return file as Data
    }

    /// An `.ico` file holding a square PNG of each of `sides` pixels.
    static func ico(_ sides: [Int]) -> Data {
        func bytes(_ value: Int, _ count: Int) -> Data { Data((0..<count).map { UInt8(value >> (8 * $0) & 0xFF) }) }
        let images = sides.map { png($0, $0) }
        var file = bytes(0, 2) + bytes(1, 2) + bytes(images.count, 2)
        var offset = 6 + 16 * images.count
        for (side, image) in zip(sides, images) {
            // The format gives a side of 256 or more as 0.
            let listed = side < 256 ? side : 0
            file += bytes(listed, 1) + bytes(listed, 1) + bytes(0, 2) + bytes(1, 2) + bytes(32, 2)
            file += bytes(image.count, 4) + bytes(offset, 4)
            offset += image.count
        }
        return images.reduce(file, +)
    }

    /// The pixel size of `data`'s image, as `<width>x<height>`.
    static func size(_ data: Data?) -> String? {
        data.flatMap(UIImage.init(data:))?.cgImage.map { "\($0.width)x\($0.height)" }
    }
}

/// What a company's site is asked for its icon, and what of its answer is taken (decision 0106).
@Suite(.timeLimit(.minutes(1)))
struct DomainIconFetcherTests {
    private static let domain = "shop.example.com"
    private static let first = "https://shop.example.com/apple-touch-icon.png"
    private static let second = "https://shop.example.com/favicon.ico"
    private let trackers = TrackerHosts(["tracker.example"])

    private func icon(_ sites: RecordingSites, for domain: String = domain) async throws -> Data? {
        try await DomainIconFetcher(transport: sites, trackers: trackers).icon(for: domain)
    }

    // MARK: What is asked

    @Test func theFirstUsableImageEndsTheAsking() async throws {
        let sites = RecordingSites { _ in .image(TestIcon.png(64, 64)) }
        #expect(TestIcon.size(try await icon(sites)) == "64x64")
        #expect(sites.urls == [Self.first])
    }

    @Test func theFaviconIsAskedForWhenTheFirstGivesNoImage() async throws {
        let sites = RecordingSites { url in
            url.path() == "/favicon.ico" ? .image(TestIcon.ico([16, 48])) : .missing
        }
        #expect(TestIcon.size(try await icon(sites)) == "48x48", "Not the largest image in the file")
        #expect(sites.urls == [Self.first, Self.second])
    }

    @Test func eachRequestIsAPlainGetThatNamesNothing() async throws {
        let sites = RecordingSites { _ in .missing }
        #expect(try await icon(sites) == nil)
        #expect(sites.requests.count == 2)
        for request in sites.requests {
            #expect(request.httpMethod == "GET" && request.httpBody == nil)
            #expect(request.timeoutInterval == 10)
            #expect(!request.httpShouldHandleCookies)
            #expect(request.allHTTPHeaderFields == [
                "User-Agent": "Mozilla/5.0", "Accept": "image/*", "Accept-Encoding": "identity",
            ])
        }
    }

    @Test func theAppsSessionKeepsNothingAndEndsAtTenSeconds() {
        let configuration = RemoteImageFetcher.configuration(timeLimit: DomainIconFetcher.timeLimit)
        #expect(configuration.timeoutIntervalForRequest == 10 && configuration.timeoutIntervalForResource == 10)
        #expect(configuration.httpCookieStorage == nil && configuration.urlCredentialStorage == nil)
        #expect(configuration.urlCache == nil && !configuration.httpShouldSetCookies)
    }

    /// A tracker's host or a subdomain of one, and anything in a mail's header that isn't a public host name.
    @Test(arguments: [
        "tracker.example", "mail.tracker.example", "localhost", "192.0.2.1", "shop.example.com:8443",
        "127.0.0.0x1", "127.0x1", "192.168.0x101", "shop.example.com/x", "user@shop.example.com", "shop..example.com", "sh\u{F6}p.example.com", "",
    ])
    func aDomainThatMayNotBeAskedIsNot(domain: String) async throws {
        let sites = RecordingSites { _ in .image(TestIcon.png(64, 64)) }
        #expect(try await icon(sites, for: domain) == nil)
        #expect(sites.urls.isEmpty)
    }

    @Test func withNoTrackerListNothingIsAsked() async throws {
        let sites = RecordingSites { _ in .image(TestIcon.png(64, 64)) }
        #expect(try await DomainIconFetcher(transport: sites, trackers: nil).icon(for: Self.domain) == nil)
        #expect(sites.urls.isEmpty)
    }

    // MARK: Redirects

    @Test(arguments: [
        "https://shop.example.com/icons/a.png", "/icons/a.png", "https://www.shop.example.com/a.png",
        "https://WWW.Shop.Example.com:443/a.png", "https://example.com/a.png", "https://cdn.shop.example.com/a.png",
        "https://static.example.com/a.png",
    ])
    func aRedirectWithinTheMainDomainIsFollowed(location: String) async throws {
        let first = Self.first
        let sites = RecordingSites { url in
            url.absoluteString == first ? .redirect(location) : .image(TestIcon.png(64, 64))
        }
        #expect(try await icon(sites) != nil)
        #expect(sites.requests.count == 2)
        #expect(sites.requests.last?.value(forHTTPHeaderField: "User-Agent") == "Mozilla/5.0")
        #expect(sites.requests.last?.value(forHTTPHeaderField: "Referer") == nil)
    }

    @Test(arguments: [
        "http://shop.example.com/a.png", "https://com/a.png", "https://myexample.com/a.png",
        "https://other.example.net/a.png", "https://shop.example.com.example.net/a.png",
        "https://shop.example.com:8443/a.png", "https://user:pass@shop.example.com/a.png", "https://tracker.example/a.png",
        "ftp://shop.example.com/a.png", "",
    ])
    func aRedirectAnywhereElseIsNot(location: String) async throws {
        let sites = RecordingSites { url in
            switch url.path() {
            case "/apple-touch-icon.png": .redirect(location, status: 302)
            case "/favicon.ico": .missing
            default: .image(TestIcon.png(64, 64))
            }
        }
        // An empty Location is the URL itself, asked again until the limit.
        let own = Set([Self.first, Self.second])
        #expect(try await icon(sites) == nil)
        #expect(Set(sites.urls) == own)
        if !location.isEmpty { #expect(sites.urls == [Self.first, Self.second]) }
    }

    /// Two owners under one shared suffix have no main domain in common, and a tracker's host is refused even within one.
    @Test(arguments: [("someone.github.io", "other.github.io"), ("shop.example.co.uk", "other.co.uk"),
                      ("shop.example.com", "click.example.com")])
    func aRedirectToAnotherOwnerOrATrackerIsNotFollowed(domain: String, target: String) async throws {
        let sites = RecordingSites { url in
            if url.host() == target { return .image(TestIcon.png(64, 64)) }
            return url.path() == "/favicon.ico" ? .missing : .redirect("https://\(target)/a.png")
        }
        let fetcher = DomainIconFetcher(transport: sites, trackers: TrackerHosts(["click.example.com"]))
        #expect(try await fetcher.icon(for: domain) == nil)
        #expect(sites.requests.allSatisfy { $0.url?.host() == domain })
    }

    @Test func atMostThreeRedirectsAreFollowed() async throws {
        func sites(redirects: Int) -> RecordingSites {
            RecordingSites { url in
                guard url.path() != "/favicon.ico" else { return .missing }
                let step = Int(url.lastPathComponent) ?? 0
                return step < redirects ? .redirect("/\(step + 1)") : .image(TestIcon.png(64, 64))
            }
        }
        let three = sites(redirects: 3)
        #expect(try await icon(three) != nil)
        #expect(three.requests.count == 4)
        let four = sites(redirects: 4)
        #expect(try await icon(four) == nil)
        #expect(four.requests.count == 5, "Four for the first path, then the favicon")
    }

    // MARK: What is accepted

    /// Each is no icon, so both paths are asked and the domain has answered.
    @Test func anythingButAUsableImageIsNoIcon() async throws {
        let html = Data("<!DOCTYPE html><html><body>Not found</body></html>".utf8)
        let whole = TestIcon.png(64, 64)
        let cases: [(String, RecordingSites.Reply)] = [
            ("404", .init(status: 404, chunks: [whole])),
            ("206", .init(status: 206, chunks: [whole])),
            ("an HTML page", .init(headers: ["Content-Type": "text/html"], chunks: [html])),
            ("nothing", .init()),
            ("a cut-off image", .image(whole.prefix(whole.count / 2))),
            ("31 pixels high", .image(TestIcon.png(200, 31))),
            ("a declared length over the limit", .init(headers: ["Content-Length": "1048577"], chunks: [whole])),
        ]
        for (name, reply) in cases {
            let sites = RecordingSites { _ in reply }
            #expect(try await icon(sites) == nil, "\(name)")
            #expect(sites.urls == [Self.first, Self.second], "\(name)")
        }
    }

    @Test func thirtyTwoPixelsIsEnough() async throws {
        #expect(TestIcon.size(try await icon(RecordingSites { _ in .image(TestIcon.png(32, 32)) })) == "32x32")
    }

    @Test func readingStopsAtOneMebibyte() async throws {
        let chunk = Data(count: 65_536)
        let sites = RecordingSites { url in
            url.path() == "/favicon.ico" ? .missing : .init(chunks: Array(repeating: chunk, count: 1_000))
        }
        #expect(try await icon(sites) == nil)
        #expect(sites.read == 17, "Read \(sites.read) chunks of 64 KiB")
    }

    /// A PNG is still an image with bytes after it, so a body of exactly the limit is taken and one byte more isn't.
    @Test func aBodyOfExactlyTheLimitIsTaken() async throws {
        let image = TestIcon.png(64, 64)
        let full = image + Data(count: DomainIconFetcher.byteLimit - image.count)
        #expect(try await icon(RecordingSites { _ in .image(full) }) != nil)
        #expect(try await icon(RecordingSites { _ in .image(full + Data(count: 1)) }) == nil)
    }

    @Test func aLargeImageIsScaledDownToAtMost120Pixels() async throws {
        for (width, height, kept) in [(180, 180, "120x120"), (400, 200, "120x60"), (100, 50, "100x50")] {
            #expect(TestIcon.size(DomainIconImage.png(from: TestIcon.png(width, height))) == kept)
        }
    }

    // MARK: What a decode may cost

    /// An interlaced PNG is unpacked whole however small it is wanted, so an image over 1024 pixels is never decoded.
    @Test func anImageOver1024PixelsIsNoIcon() throws {
        #expect(TestIcon.size(DomainIconImage.png(from: try TestIcon.file(.png, side: 1_024))) == "120x120")
        #expect(DomainIconImage.png(from: try TestIcon.file(.png, side: 1_025)) == nil)
        #expect(DomainIconImage.png(from: TestIcon.png(1_025, 40)) == nil)
        #expect(DomainIconImage.png(from: TestIcon.ico([1_025])) == nil, "In an .ico file")
    }

    /// Each other type has costs of its own: a TIFF can hold thousands of images that take seconds to read.
    @Test func onlyPNGAndICOAreDecoded() throws {
        for type in [UTType.png, .ico] {
            #expect(DomainIconImage.png(from: try TestIcon.file(type, side: 64)) != nil, "\(type)")
        }
        for type in [UTType.jpeg, .gif, .tiff, .bmp] {
            #expect(DomainIconImage.png(from: try TestIcon.file(type, side: 64)) == nil, "\(type)")
        }
    }

    @Test func oneIconIsDecodedAtATime() async {
        let running = Mutex((now: 0, most: 0))
        await withTaskGroup { group in
            for _ in 0..<8 {
                group.addTask {
                    _ = await DomainIconImage.decoded(from: Data()) { _ in
                        running.withLock {
                            $0.now += 1
                            $0.most = max($0.most, $0.now)
                        }
                        Thread.sleep(forTimeInterval: 0.01)
                        running.withLock { $0.now -= 1 }
                        return nil
                    }
                }
            }
        }
        #expect(running.withLock { $0.most } == 1)
    }

    // MARK: No answer

    /// The network or the site failing isn't an answer, and the second path isn't tried after it. A failed handshake or
    /// a bad certificate may be a hotel's sign-in page.
    @Test func aFailureOfTheNetworkIsNoAnswer() async {
        for code in [URLError.notConnectedToInternet, .timedOut, .cannotFindHost, .networkConnectionLost,
                     .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasUnknownRoot,
                     .serverCertificateHasBadDate, .serverCertificateNotYetValid] {
            let sites = RecordingSites { _ in throw URLError(code) }
            await #expect(throws: DomainIconFetcher.NoAnswer.self, "\(code)") { try await icon(sites) }
            #expect(sites.urls == [Self.first])
        }
        for status in [500, 503] {
            let sites = RecordingSites { _ in .init(status: status) }
            await #expect(throws: DomainIconFetcher.NoAnswer.self, "\(status)") { try await icon(sites) }
            #expect(sites.urls == [Self.first])
        }
    }

    @Test func aCompressedAnswerIsAnAnswer() async throws {
        #expect(try await icon(RecordingSites { _ in throw RemoteImageFetcher.Failure.encoded }) == nil)
    }

    /// Sign-out cancels a request. That says nothing of the domain, and the second path isn't asked.
    @Test func ourOwnCancellationIsNoAnswer() async throws {
        let sites = RecordingSites { _ in
            withUnsafeCurrentTask { $0?.cancel() }
            throw URLError(.cancelled)
        }
        await #expect(throws: CancellationError.self) { try await Task { try await icon(sites) }.value }
        #expect(sites.urls == [Self.first])
    }
}
