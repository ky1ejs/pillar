import Foundation
import PillarSync
import WebKit

/// Answers a mail web view's `pillar-image:` requests (decision 0069). A token exists only once the check approved
/// its image, and only for the load it was issued in, so a URL the mail wrote itself, or one from an earlier load,
/// fails at once with no connection. An approved token's image is fetched in the app (`RemoteImageFetching`),
/// when `RemoteImageFetchSlots` has a place for it. The load's hold request stays open until the check is done.
@MainActor
public final class RemoteImageSchemeHandler: NSObject, WKURLSchemeHandler {
    private let fetcher: any RemoteImageFetching
    private let slots: RemoteImageFetchSlots
    private let page = UUID()
    private let cache: RemoteImageCache?
    private let cacheGeneration: Int?
    /// The current load's tracker list, which every fetch is checked against again.
    public private(set) var trackers = TrackerHosts(text: "")
    /// The current load's approved URLs by token, and the token issued for each URL.
    private var approved: [String: URL] = [:]
    private var tokens: [URL: String] = [:]
    private var hold: String?
    private var held: [ObjectIdentifier: any WKURLSchemeTask] = [:]
    /// Requests being fetched, by the task WebKit gave, with their place in `slots`. WebKit's `stop` removes one,
    /// after which it gets nothing.
    private var running: [ObjectIdentifier: Task<Void, Never>] = [:]
    /// Each request's place in `slots`, held or waited for, by the task WebKit gave.
    private var places: [ObjectIdentifier: UUID] = [:]
    /// Whether an approved image of the current load failed to arrive.
    private var missedImage = false

    /// Whether every approved image asked for so far has arrived.
    public var hasEveryImage: Bool { !missedImage && running.isEmpty && places.isEmpty }

    public init(fetcher: any RemoteImageFetching, slots: RemoteImageFetchSlots, cache: RemoteImageCache?) {
        self.fetcher = fetcher
        self.slots = slots
        self.cache = cache
        cacheGeneration = cache?.generation
    }

    /// A new load of the mail: every earlier token stops working, and the new load's hold token is returned.
    public func begin(trackers: TrackerHosts) -> String {
        release()
        self.trackers = trackers
        missedImage = false
        approved = [:]
        tokens = [:]
        let token = Self.newToken()
        hold = token
        return token
    }

    /// The token for an approved URL in this load, the same one each time the URL comes up.
    public func token(for url: URL) -> String {
        if let token = tokens[url] { return token }
        let token = Self.newToken()
        tokens[url] = token
        approved[token] = url
        return token
    }

    public func knownDimensions(for urls: [URL]) async -> [URL: RemoteImageCache.ImageDimensions] {
        guard !urls.isEmpty, let cache, let cacheGeneration else { return [:] }
        let hints = await cache.knownDimensions(for: urls, generation: cacheGeneration)
        return cache.generation == cacheGeneration ? hints : [:]
    }

    /// The check is done: the hold request ends, and nothing more is held this load.
    public func release() {
        hold = nil
        let waiting = held
        held = [:]
        for task in waiting.values { task.didFailWithError(URLError(.cancelled)) }
    }

    /// 128 random bits, in hex: no mail can guess one.
    private static func newToken() -> String {
        var generator = SystemRandomNumberGenerator()
        return (0..<2).map { _ in String(format: "%016llx", generator.next() as UInt64) }.joined()
    }

    public func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        let key = ObjectIdentifier(urlSchemeTask)
        let url = urlSchemeTask.request.url
        let token = url.map { String($0.absoluteString.drop { $0 != ":" }.dropFirst()) } ?? ""
        if let hold, token == hold {
            held[key] = urlSchemeTask
            return
        }
        guard let url, let remote = approved[token], RemoteImages.allows(remote, trackers: trackers) else {
            urlSchemeTask.didFailWithError(URLError(.resourceUnavailable))
            return
        }
        if let cache, let generation = cacheGeneration {
            running[key] = Task { [weak self] in
                let image = await cache.image(at: remote, generation: generation)
                guard let self, running.removeValue(forKey: key) != nil else { return }
                guard cache.generation == generation else {
                    missedImage = true
                    urlSchemeTask.didFailWithError(CancellationError())
                    return
                }
                if let image {
                    serve(image, at: url, to: urlSchemeTask)
                } else {
                    fetch(remote, at: url, to: urlSchemeTask)
                }
            }
        } else {
            fetch(remote, at: url, to: urlSchemeTask)
        }
    }

    private func serve(_ image: (data: Data, mimeType: String), at url: URL, to task: any WKURLSchemeTask) {
        task.didReceive(URLResponse(
            url: url, mimeType: image.mimeType, expectedContentLength: image.data.count, textEncodingName: nil))
        task.didReceive(image.data)
        task.didFinish()
    }

    private func fetch(_ remote: URL, at url: URL, to urlSchemeTask: any WKURLSchemeTask) {
        let key = ObjectIdentifier(urlSchemeTask)
        let fetcher = fetcher, trackers = trackers, slots = slots, place = UUID()
        places[key] = place
        slots.wait(place, on: page) { [weak self] in
            guard let self, places[key] == place else { return false }
            running[key] = Task { [weak self] in
                let result: Result<(data: Data, mimeType: String)?, any Error>
                do {
                    let cache = self?.cache
                    let generation = self?.cacheGeneration
                    if let cache, let generation, cache.generation != generation { throw CancellationError() }
                    // Another page may have filled the cache while this request waited for a slot.
                    if let cache, let generation, let image = await cache.image(at: remote, generation: generation) {
                        guard cache.generation == generation else { throw CancellationError() }
                        result = .success(image)
                    } else {
                        try Task.checkCancellation()
                        if let cache, let generation, cache.generation != generation { throw CancellationError() }
                        let image = try await fetcher.image(at: remote, trackers: trackers) { [weak self] part in
                            try Task.checkCancellation()
                            guard self?.places[key] == place, cache?.generation == generation else {
                                throw CancellationError()
                            }
                            switch part {
                            case .response(let mimeType, let expectedLength):
                                urlSchemeTask.didReceive(URLResponse(url: url, mimeType: mimeType,
                                                                     expectedContentLength: expectedLength,
                                                                     textEncodingName: nil))
                            case .data(let chunk):
                                urlSchemeTask.didReceive(chunk)
                            }
                        }
                        try Task.checkCancellation()
                        if let cache, let generation {
                            try? await cache.store(image.data, mimeType: image.mimeType, at: remote, generation: generation)
                            guard cache.generation == generation else { throw CancellationError() }
                        }
                        result = .success(nil)
                    }
                } catch {
                    result = .failure(error)
                }
                slots.leave(place)
                guard let self, places[key] == place, running.removeValue(forKey: key) != nil else { return }
                places[key] = nil
                switch result {
                case .success(let image):
                    if let image {
                        serve(image, at: url, to: urlSchemeTask)
                    } else {
                        urlSchemeTask.didFinish()
                    }
                case .failure(let error):
                    missedImage = true
                    urlSchemeTask.didFailWithError(error)
                }
            }
            return true
        }
    }

    public func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {
        let key = ObjectIdentifier(urlSchemeTask)
        held.removeValue(forKey: key)
        let task = running.removeValue(forKey: key)
        task?.cancel()
        if let place = places.removeValue(forKey: key), task == nil {
            slots.cancelWaiting(place, on: page)
        }
    }
}

/// The places for remote image fetches, shared by every mail page in the app (decision 0069): at most `limit`
/// run at once, whichever pages asked, so all fetches together hold at most `limit` times
/// `RemoteImageFetcher.byteLimit` in memory. Waiting pages take turns, oldest request first within each page.
@MainActor
public final class RemoteImageFetchSlots {
    public static let shared = RemoteImageFetchSlots(limit: 6)

    let limit: Int
    private var running: Set<UUID> = []
    private var waiting: [UUID: [(place: UUID, start: () -> Bool)]] = [:]
    private var turns: [UUID] = []

    #if DEBUG
    // Public for the app's tests, which load pages on slots of their own, until the pages move here (PILLAR-272).
    public var waitingPages: Int { turns.count }

    public init(limit: Int) {
        self.limit = limit
    }
    #else
    init(limit: Int) {
        self.limit = limit
    }
    #endif

    /// Queues `place`; `start` runs once a place is free, and returns false if the request no longer wants it.
    func wait(_ place: UUID, on page: UUID, start: @escaping () -> Bool) {
        if waiting[page] == nil { turns.append(page) }
        waiting[page, default: []].append((place, start))
        startWaiting()
    }

    /// Removes a queued request. A cancelled running fetch keeps its slot until its task returns.
    func cancelWaiting(_ place: UUID, on page: UUID) {
        waiting[page]?.removeAll { $0.place == place }
        if waiting[page]?.isEmpty == true {
            waiting[page] = nil
            turns.removeAll { $0 == page }
        }
    }

    /// Frees a slot once its task returns.
    func leave(_ place: UUID) {
        if running.remove(place) != nil { startWaiting() }
    }

    private func startWaiting() {
        while running.count < limit, !turns.isEmpty {
            let page = turns.removeFirst()
            guard let next = waiting[page]?.removeFirst() else { continue }
            if waiting[page]?.isEmpty == true {
                waiting[page] = nil
            } else {
                turns.append(page)
            }
            running.insert(next.place)
            if !next.start() { running.remove(next.place) }
        }
    }
}
