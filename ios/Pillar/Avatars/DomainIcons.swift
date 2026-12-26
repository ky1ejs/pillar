import Foundation
import Observation
import PillarStore
import PillarSync
import SwiftUI
import os

/// The icons of the companies whose verified mail the user has opened (decision 0106). A domain is asked once, after an
/// open, and what it answered is kept until sign-out: the result in the store, the icon in a folder of its own.
@Observable @MainActor
final class DomainIcons {
    /// Changes when an icon lands on disk or all are removed, so avatars on screen look again.
    private(set) var version = 0

    @ObservationIgnored private let store: MailStore
    @ObservationIgnored private let fetcher: DomainIconFetcher
    /// The remote images' cache type on another folder, with a file per domain and no limit: an evicted icon would
    /// never be asked for again.
    @ObservationIgnored private let cache: RemoteImageCache
    @ObservationIgnored private let isOnline: @Sendable () async -> Bool
    @ObservationIgnored private let now: @Sendable () -> Date
    /// The domains being asked, at most `limit` at once, and those waiting for a place, in order. One thread can hold
    /// mail from many domains.
    @ObservationIgnored private var requests: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var waiting: [String] = []
    private static let limit = 3
    /// Icons read from disk already.
    @ObservationIgnored private let inMemory = NSCache<NSString, UIImage>()

    init(store: MailStore, fetcher: DomainIconFetcher, folder: URL, isOnline: @escaping @Sendable () async -> Bool,
         now: @escaping @Sendable () -> Date = { .now }) {
        self.store = store
        self.fetcher = fetcher
        cache = RemoteImageCache(folder: folder, limit: .max)
        self.isOnline = isOnline
        self.now = now
    }

    // MARK: Asking

    /// The user has opened verified mail from `domains`, which the store has recorded: asks each that hasn't answered
    /// yet for its icon. The one thing that starts a request.
    func opened(_ domains: Set<String>) {
        for domain in domains
        where requests[domain] == nil && !waiting.contains(domain) && fetcher.mayAsk(domain) {
            waiting.append(domain)
        }
        startWaiting()
    }

    private func startWaiting() {
        while requests.count < Self.limit, !waiting.isEmpty {
            let domain = waiting.removeFirst(), generation = cache.generation
            requests[domain] = Task {
                let found = await ask(domain, generation: generation)
                guard cache.generation == generation, !Task.isCancelled else { return }
                requests[domain] = nil
                if found { version += 1 }
                startWaiting()
            }
        }
    }

    /// Whether `domain` was asked and its icon kept. Offline, it isn't asked and nothing is noted, so the next open
    /// tries. `generation` is the cache's as the mail was opened, which sign-out moves on.
    nonisolated private func ask(_ domain: String, generation: Int) async -> Bool {
        guard await isOnline(), !Task.isCancelled else { return false }
        let date = now()
        do {
            guard try store.claimIconRequest(domain: domain, at: date) else { return false }
            let icon = try await fetcher.icon(for: domain)
            if let icon {
                try await cache.store(icon, mimeType: "image/png", at: Self.fileURL(domain), generation: generation)
            }
            guard cache.generation == generation, !Task.isCancelled else { return false }
            try store.recordIconResult(icon == nil ? .noIcon : .icon, domain: domain, claimedAt: date)
            return icon != nil
        } catch {
            // The domain stays out of the log: it says whose mail was opened.
            Logger(subsystem: "dev.kylejs.pillar", category: "mail")
                .notice("no domain icon: \(String(describing: type(of: error)), privacy: .public)")
            return false
        }
    }

    // MARK: Showing

    /// The icon if it has been read from disk already, for a view's first frame.
    func iconInMemory(for domain: String) -> UIImage? { inMemory.object(forKey: domain as NSString) }

    /// The domain's icon, read from disk off the main thread. Nil when there is none.
    func icon(for domain: String) async -> UIImage? {
        if let image = iconInMemory(for: domain) { return image }
        let generation = cache.generation
        guard let file = await cache.image(at: Self.fileURL(domain), generation: generation),
              let image = await UIImage(data: file.data)?.byPreparingForDisplay(),
              cache.generation == generation else { return nil }
        inMemory.setObject(image, forKey: domain as NSString)
        return image
    }

    /// The URL that names a domain's file in the cache. It is never requested.
    nonisolated private static func fileURL(_ domain: String) -> URL {
        var url = URLComponents()
        url.scheme = "https"
        url.host = domain
        return url.url ?? URL(filePath: "/")
    }

    // MARK: Sign-out

    /// Stops every request under way or waiting.
    func cancelRequests() {
        waiting = []
        for request in requests.values { request.cancel() }
        requests = [:]
    }

    /// With the store erased: removes every icon. A request that ends later keeps nothing.
    func removeAll() async throws {
        cancelRequests()
        defer {
            // Any begun while the files went has the old generation, so it would never give its place back.
            cancelRequests()
            inMemory.removeAllObjects()
            version += 1
        }
        try await cache.removeAllFiles()
    }
}

extension EnvironmentValues {
    /// Where avatars get companies' icons. Nil shows initials for everyone.
    @Entry var domainIcons: DomainIcons?
}
