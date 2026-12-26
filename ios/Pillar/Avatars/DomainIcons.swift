import Foundation
import Observation
import PillarStore
import PillarSync
import SwiftUI
import os

/// The icons of the companies whose verified mail the user has opened (decision 0106). After an open, a walk asks the
/// sender's domain, then each parent up to the company's main domain, until a host has an icon (decision 0109). Each
/// host is asked once, for every domain at or below it, and what it answered is kept until sign-out: the result in the
/// store, the icon in a folder of its own.
@Observable @MainActor
final class DomainIcons {
    /// Changes when an icon lands on disk or all are removed, so avatars on screen look again.
    private(set) var version = 0

    @ObservationIgnored private let store: MailStore
    @ObservationIgnored private let fetcher: DomainIconFetcher
    /// The remote images' cache type on another folder, with a file per host and no limit: an evicted icon would
    /// never be asked for again.
    @ObservationIgnored private let cache: RemoteImageCache
    @ObservationIgnored private let isOnline: @Sendable () async -> Bool
    @ObservationIgnored private let now: @Sendable () -> Date
    /// The walks under way, by the domain each began at, at most `limit` at once, and the domains waiting for a place,
    /// in order. One thread can hold mail from many domains.
    @ObservationIgnored private var walks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var waiting: [String] = []
    private static let limit = 3
    /// The hosts being asked, each for every walk that comes to it meanwhile.
    @ObservationIgnored private var requests: [String: Task<Level, any Error>] = [:]
    /// Icons read from disk already, by the sender's domain and by the host that gave them.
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

    /// The user has opened verified mail from `domains`, which the store has recorded: looks for the icon of each that
    /// isn't settled yet. The one thing that starts a request.
    func opened(_ domains: Set<String>) {
        for domain in domains where walks[domain] == nil && !waiting.contains(domain) { waiting.append(domain) }
        startWaiting()
    }

    private func startWaiting() {
        while walks.count < Self.limit, !waiting.isEmpty {
            let domain = waiting.removeFirst(), generation = cache.generation
            walks[domain] = Task {
                let found = await walk(from: domain, generation: generation)
                guard cache.generation == generation, !Task.isCancelled else { return }
                walks[domain] = nil
                if found { version += 1 }
                startWaiting()
            }
        }
    }

    /// What a walk got at one host.
    private enum Level {
        /// The host's result, and whether it came now rather than from the store.
        case answered(DomainIconResult, isNew: Bool)
        /// DNS found no such host for the request claimed then, which is also how a network without DNS looks.
        case notFound(claimedAt: Date)
        /// The network or the host failed, now or within the last day.
        case unreached
    }

    /// Whether the walk up from `domain` found an icon. Offline, nothing is asked or noted, so the next open tries.
    /// `generation` is the cache's as the mail was opened, which sign-out moves on.
    nonisolated private func walk(from domain: String, generation: Int) async -> Bool {
        guard await isOnline(), !Task.isCancelled else { return false }
        let date = now(), hosts = fetcher.hosts(for: domain)
        do {
            guard !hosts.isEmpty, try store.claimIconRequest(domain: domain, at: date) else { return false }
            var notFound: [(host: String, claimedAt: Date)] = []
            var allReached = true
            for host in hosts {
                let level = try await level(at: host, from: domain, claimedAt: date, generation: generation)
                guard cache.generation == generation, !Task.isCancelled else { return false }
                switch level {
                case .answered(let result, let isNew):
                    if isNew {
                        // The network works, so the hosts below that DNS didn't find don't exist.
                        for missing in notFound {
                            try store.recordIconAnswer(.noIcon, host: missing.host, claimedAt: missing.claimedAt)
                        }
                        notFound = []
                    }
                    if result == .icon {
                        try store.recordIconResult(.icon, domain: domain, host: host, claimedAt: date)
                        return true
                    }
                case .notFound(let claimedAt):
                    notFound.append((host, claimedAt))
                case .unreached:
                    allReached = false
                }
            }
            if allReached, notFound.isEmpty { try store.recordIconResult(.noIcon, domain: domain, claimedAt: date) }
        } catch {
            log(error)
        }
        return false
    }

    /// What `host` gives: asks it, unless it has answered or another walk is asking it now.
    private func level(at host: String, from domain: String, claimedAt: Date, generation: Int) async throws -> Level {
        if let request = requests[host] { return try await request.value }
        let request = Task { try await ask(host, from: domain, claimedAt: claimedAt, generation: generation) }
        requests[host] = request
        // After a sign-out the place may be a later request's.
        defer { if requests[host] == request { requests[host] = nil } }
        return try await request.value
    }

    /// Asks `host` if the store allows it, and keeps its icon and its answer. Throws when the walk should end.
    nonisolated private func ask(
        _ host: String, from domain: String, claimedAt: Date, generation: Int
    ) async throws -> Level {
        switch try store.claimIconHost(host, forWalkFrom: domain, claimedAt: claimedAt) {
        case .answered(let result): return .answered(result, isNew: false)
        case .refused: return .unreached
        case .claimed: break
        }
        let icon: Data?
        do {
            icon = try await fetcher.icon(for: host)
        } catch DomainIconFetcher.NoAnswer.notFound {
            return .notFound(claimedAt: claimedAt)
        } catch DomainIconFetcher.NoAnswer.offline {
            throw DomainIconFetcher.NoAnswer.offline
        } catch {
            try Task.checkCancellation()
            log(error)
            return .unreached
        }
        if let icon {
            try await cache.store(icon, mimeType: "image/png", at: Self.fileURL(host), generation: generation)
        }
        guard cache.generation == generation, !Task.isCancelled else { throw CancellationError() }
        let result = icon == nil ? DomainIconResult.noIcon : .icon
        try store.recordIconAnswer(result, host: host, claimedAt: claimedAt)
        return .answered(result, isNew: true)
    }

    /// Leaves the domain out of the log: it says whose mail was opened.
    nonisolated private func log(_ error: any Error) {
        Logger(subsystem: "dev.kylejs.pillar", category: "mail")
            .notice("no domain icon: \(String(describing: type(of: error)), privacy: .public)")
    }

    // MARK: Showing

    /// The icon if it has been read from disk already, for a view's first frame.
    func iconInMemory(for domain: String) -> UIImage? { inMemory.object(forKey: domain as NSString) }

    /// The icon the walk from `domain` ended at, read from disk off the main thread. Nil when there is none.
    func icon(for domain: String) async -> UIImage? {
        if let image = iconInMemory(for: domain) { return image }
        let generation = cache.generation
        guard let host = await iconHost(for: domain), let image = await icon(at: host, generation: generation),
              cache.generation == generation else { return nil }
        inMemory.setObject(image, forKey: domain as NSString)
        return image
    }

    nonisolated private func iconHost(for domain: String) async -> String? { try? store.iconHost(for: domain) }

    /// The icon `host` gave: one image, whichever domains show it.
    private func icon(at host: String, generation: Int) async -> UIImage? {
        let key = "host \(host)" as NSString
        if let image = inMemory.object(forKey: key) { return image }
        guard let file = await cache.image(at: Self.fileURL(host), generation: generation),
              let image = await UIImage(data: file.data)?.byPreparingForDisplay(),
              cache.generation == generation else { return nil }
        inMemory.setObject(image, forKey: key)
        return image
    }

    /// The URL that names a host's file in the cache. It is never requested.
    nonisolated private static func fileURL(_ host: String) -> URL {
        var url = URLComponents()
        url.scheme = "https"
        url.host = host
        return url.url ?? URL(filePath: "/")
    }

    // MARK: Sign-out

    /// Stops every walk under way or waiting, and their requests.
    func cancelRequests() {
        waiting = []
        for walk in walks.values { walk.cancel() }
        for request in requests.values { request.cancel() }
        walks = [:]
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
