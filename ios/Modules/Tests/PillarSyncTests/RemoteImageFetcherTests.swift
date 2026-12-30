import Foundation
import PillarSyncTesting
import Synchronization
import Testing
@testable import PillarSync

/// FR-25: what the app's fetch of a remote image sends and takes. Fixtures on example.com; nothing here leaves the device:
/// the app's transport is tested against a listener on the loopback.
struct RemoteImageFetcherTests {
    private let trackers = TrackerHosts(["tracker.example", "t.example.com"])
    private let real = URL(string: "https://www.example.com/i.png")!

    /// FR-25: the app's fetch keeps no cookie, credential or cache, and sends no `Referer` and no `User-Agent`
    /// that names the app.
    @Test func theFetchSendsAndKeepsNothing() throws {
        let request = RemoteImageFetcher.request(for: real)
        #expect(request.value(forHTTPHeaderField: "User-Agent") == "Mozilla/5.0")
        #expect(request.value(forHTTPHeaderField: "Referer") == nil)
        #expect(request.value(forHTTPHeaderField: "Cookie") == nil)
        #expect(!request.httpShouldHandleCookies)
        #expect(request.cachePolicy == .reloadIgnoringLocalAndRemoteCacheData)
        #expect(request.value(forHTTPHeaderField: "Accept-Encoding") == "identity")
        let configuration = RemoteImageFetcher.configuration()
        #expect(configuration.timeoutIntervalForResource == 30, "A trickling host could hold a fetch open")
        #expect(configuration.timeoutIntervalForRequest == 30)
        #expect(configuration.urlCache == nil)
        #expect(configuration.httpCookieStorage == nil)
        #expect(configuration.urlCredentialStorage == nil)
        #expect(!configuration.httpShouldSetCookies)
        #expect(configuration.httpCookieAcceptPolicy == .never)
    }

    /// The fetch refuses http and tracker hosts itself, before any request.
    @Test(arguments: ["http://www.example.com/a.png", "https://t.example.com/o.gif", "https://open.tracker.example./o",
                      "cid:logo@example.com"])
    func theFetchRefusesWhatTheCheckWould(url: String) async {
        await #expect(throws: RemoteImageFetcher.Failure.refused) {
            try await RemoteImageFetcher.shared.image(at: URL(string: url)!, trackers: trackers)
        }
    }

    /// FR-25, decision 0069: an image is kept to `RemoteImageFetcher.byteLimit` bytes. A body that runs past it
    /// fails the image once the limit is passed, without reading the rest; one sent compressed, a declared length
    /// over it, and a type that isn't an image fail before any of the body is read.
    @Test func theFetchStopsAtTheByteLimit() async throws {
        let chunk = 65_536, limit = RemoteImageFetcher.byteLimit
        let mostChunks = limit / chunk + 1
        let endless = ServedBody(headers: ["Content-Type": "image/png"], chunk: chunk, chunks: 1_000)
        await #expect(throws: RemoteImageFetcher.Failure.tooLarge) {
            try await RemoteImageFetcher(transport: endless).image(at: real, trackers: trackers)
        }
        #expect(endless.read <= mostChunks, "Read \(endless.read) chunks of \(chunk) bytes")
        let compressed = ServedBody(headers: ["Content-Type": "image/png", "Content-Encoding": "gzip",
                                              "Content-Length": "20000"], chunk: chunk, chunks: 1_000)
        await #expect(throws: RemoteImageFetcher.Failure.encoded) {
            try await RemoteImageFetcher(transport: compressed).image(at: real, trackers: trackers)
        }
        #expect(compressed.read == 0)
        let declared = ServedBody(headers: ["Content-Type": "image/png", "Content-Length": "\(limit + 1)"],
                                  chunk: chunk, chunks: 1)
        await #expect(throws: RemoteImageFetcher.Failure.tooLarge) {
            try await RemoteImageFetcher(transport: declared).image(at: real, trackers: trackers)
        }
        #expect(declared.read == 0)
        let page = ServedBody(headers: ["Content-Type": "text/html"], chunk: chunk, chunks: 1)
        await #expect(throws: RemoteImageFetcher.Failure.notAnImage) {
            try await RemoteImageFetcher(transport: page).image(at: real, trackers: trackers)
        }
        #expect(page.read == 0)
    }

    /// An image under the limit comes through whole, with its type.
    @Test func anImageUnderTheLimitLoads() async throws {
        let body = ServedBody(headers: ["Content-Type": "IMAGE/PNG"], chunk: 1_000, chunks: 3)
        let image = try await RemoteImageFetcher(transport: body).image(at: real, trackers: trackers)
        #expect(image.data.count == 3_000)
        #expect(image.mimeType == "image/png")
    }

    /// FR-25: a body cut short cannot be mistaken for a complete image and kept on disk.
    @Test func aCutOffImageFails() async {
        let body = ServedBody(headers: ["Content-Type": "image/png", "Content-Length": "4000"],
                              chunk: 1000, chunks: 3)
        await #expect(throws: URLError(.networkConnectionLost)) {
            try await RemoteImageFetcher(transport: body).image(at: real, trackers: trackers)
        }
    }

    /// FR-25, decision 0069: the app's own transport asks for an image as it is, and refuses one sent with
    /// `Content-Encoding: gzip` before URLSession unpacks any of it: 24 MiB of zeros, under 30 KB on the wire,
    /// would otherwise be unpacked far past the limit before a reader could count it.
    @Test func theTransportRefusesACompressedBody() async throws {
        let zeros = try (Data(count: 24 << 20) as NSData).compressed(using: .zlib) as Data
        // A gzip header and the deflated zeros. The trailer's checksum is left off: nothing reads that far.
        let gzip = Data([0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 0xff]) + zeros
        let listener = try await BodyListener(headers: "Content-Type: image/png\r\nContent-Encoding: gzip\r\n",
                                              body: gzip)
        defer { listener.stop() }
        await #expect(throws: RemoteImageFetcher.Failure.encoded) {
            _ = try await openPatiently(listener)
        }
        #expect(listener.asked.lowercased().contains("accept-encoding: identity"), "\(listener.asked)")
    }

    /// FR-25, decision 0069: the app's own transport ends a body that passes `RemoteImageFetcher.byteLimit`, so no
    /// more than that reaches the fetch, whatever the server sends.
    @Test func theTransportStopsAtTheByteLimit() async throws {
        let listener = try await BodyListener(headers: "Content-Type: image/png\r\n", body: Data(count: 24 << 20))
        defer { listener.stop() }
        let (_, body) = try await openPatiently(listener)
        var read = 0
        await #expect(throws: RemoteImageFetcher.Failure.tooLarge) {
            for try await chunk in body { read += chunk.count }
        }
        #expect(read <= RemoteImageFetcher.byteLimit, "Passed on \(read) bytes")
    }

    /// Opens `listener`'s image on the app's own transport, with 60 seconds in place of the app's 30, which busy tests
    /// beside this one can use up.
    private func openPatiently(_ listener: BodyListener) async throws
        -> (response: URLResponse, body: AsyncThrowingStream<Data, any Error>) {
        var request = listener.request
        request.timeoutInterval = 60
        let transport = RemoteImageFetcher.SessionTransport(configuration: RemoteImageFetcher.configuration(timeLimit: 60))
        return try await transport.open(request, trackers: trackers)
    }
}

/// Serves a 200 answer with `headers` and a body of `chunks` chunks of zeros, `chunk` bytes each, made only as they
/// are read, and counts the chunks read.
private final class ServedBody: RemoteImageTransport {
    private let headers: [String: String]
    private let chunk: Int
    private let chunks: Int
    private let count = Mutex(0)

    init(headers: [String: String], chunk: Int, chunks: Int) {
        self.headers = headers
        self.chunk = chunk
        self.chunks = chunks
    }

    var read: Int { count.withLock { $0 } }

    func open(_ request: URLRequest, trackers: TrackerHosts) async throws
        -> (response: URLResponse, body: AsyncThrowingStream<Data, any Error>) {
        let url = try #require(request.url)
        let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                                    headerFields: headers))
        let chunk = chunk, chunks = chunks
        let body = AsyncThrowingStream<Data, any Error> { [self] in
            let index = self.count.withLock { read in
                read += 1
                return read
            }
            return index <= chunks ? Data(count: chunk) : nil
        }
        return (response, body)
    }
}
