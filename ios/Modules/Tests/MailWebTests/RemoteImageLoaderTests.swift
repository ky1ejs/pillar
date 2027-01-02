import Foundation
import PillarSync
import Testing
import WebKit
@testable import MailWeb

/// What answers a page's `pillar-image:` requests, asked as WebKit asks it but with no page and no window: the bytes go to
/// a `WKURLSchemeTask` of the test's own.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct RemoteImageLoaderTests {
    /// FR-25: the scheme task receives bytes before EOF, and only a complete response reaches disk.
    @Test(arguments: [200, 206, 204, 226])
    func remoteImageChunksReachTheSchemeBeforeCaching(status: Int) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "RemoteImages-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = RemoteImageCache(folder: folder)
        let url = URL(string: "https://www.example.com/logo.png")!
        let webView = WKWebView()
        let complete = Data([1, 2, 3, 4, 5, 6])
        let first = Data(complete.prefix(3))
        let cases = status == 200 ? [true, false] : [false]
        for shouldComplete in cases {
            var headers = ["Content-Type": "image/png", "Content-Length": status == 200 ? "6" : "3"]
            if status == 206 { headers["Content-Range"] = "bytes 0-2/6" }
            let response = try #require(HTTPURLResponse(url: url, statusCode: status,
                                                         httpVersion: "HTTP/1.1", headerFields: headers))
            let (body, sender) = AsyncThrowingStream<Data, any Error>.makeStream()
            defer { sender.finish() }
            let fetcher = RemoteImageFetcher(transport: ControlledImageBody(response: response, body: body))
            let handler = RemoteImageSchemeHandler(fetcher: fetcher, slots: RemoteImageFetchSlots(limit: 1),
                                                   cache: cache)
            _ = handler.begin(trackers: TrackerHosts([]))
            let token = handler.token(for: url)
            let task = RecordingImageSchemeTask(url: URL(string: "pillar-image:\(token)")!)
            handler.webView(webView, start: task)

            sender.yield(first)
            if status == 200 {
                try #require(await eventually { task.data == first })
                #expect(task.response?.mimeType == "image/png")
                #expect(task.response?.expectedContentLength == 6)
                #expect(!task.finished)
                #expect(task.error == nil)
                #expect(await cache.image(at: url, generation: cache.generation) == nil)
                if shouldComplete { sender.yield(Data(complete.suffix(3))) }
            }
            sender.finish()
            try #require(await eventually { task.finished || task.error != nil })

            let stored = await cache.image(at: url, generation: cache.generation)
            if shouldComplete {
                #expect(task.data == complete)
                #expect(task.finished)
                #expect(stored?.data == complete)
                #expect(stored?.mimeType == "image/png")
                try await cache.removeAllFiles()
            } else {
                #expect(!task.finished)
                #expect(stored == nil)
                #expect(!FileManager.default.fileExists(atPath: folder.path))
                if status == 200 {
                    #expect(task.error as? URLError == URLError(.networkConnectionLost))
                } else {
                    #expect(task.error.map { "\($0)" } == "status(\(status))")
                    #expect(task.response == nil)
                    #expect(task.data.isEmpty)
                }
            }
        }
    }

    @Test func cancellingWaitingImagesLeavesTheOtherPageInLine() {
        let slots = RemoteImageFetchSlots(limit: 1)
        let first = UUID(), second = UUID()
        let running = UUID(), cancelled = UUID(), next = UUID()
        var starts: [UUID] = []
        for (place, page) in [(running, first), (cancelled, first), (next, second)] {
            slots.wait(place, on: page) {
                starts.append(place)
                return true
            }
        }
        slots.cancelWaiting(cancelled, on: first)
        #expect(starts == [running])
        slots.leave(running)
        slots.leave(running)
        #expect(starts == [running, next])
        slots.leave(next)
    }
}

/// Leaves the body open until the test supplies more bytes or ends it.
private struct ControlledImageBody: RemoteImageTransport {
    let response: HTTPURLResponse
    let body: AsyncThrowingStream<Data, any Error>

    func open(_ request: URLRequest, trackers: TrackerHosts) async throws
        -> (response: URLResponse, body: AsyncThrowingStream<Data, any Error>) {
        (response, body)
    }
}

private final class RecordingImageSchemeTask: NSObject, WKURLSchemeTask {
    let request: URLRequest
    private(set) var response: URLResponse?
    private(set) var data = Data()
    private(set) var error: (any Error)?
    private(set) var finished = false

    init(url: URL) { request = URLRequest(url: url) }

    func didReceive(_ response: URLResponse) { self.response = response }
    func didReceive(_ data: Data) { self.data.append(data) }
    func didFinish() { finished = true }
    func didFailWithError(_ error: any Error) { self.error = error }
}

/// Whether `condition` holds within 30 seconds, checked every hundredth of a second (decision 0176).
@MainActor
private func eventually(_ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(30)
    while ContinuousClock.now < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}
