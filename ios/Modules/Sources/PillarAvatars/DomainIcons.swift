import CoreGraphics
import Foundation
import ImageIO
import Observation
import PillarStore
import PillarSync
import SwiftUI
import os

/// Where a company's record of its published logo comes from (decision 0135).
public protocol CompanyLogoRecords: Sendable {
    /// The URL of the logo that the record of `mainDomain` names, or nil if it has no record or its record names none.
    /// Throws when that can't be told now.
    func logoURL(for mainDomain: String) async throws -> URL?
}

/// The pictures of the companies whose verified mail the user has opened (decision 0106). After an open, a walk looks
/// for the logo the company's main domain publishes (decision 0135), and if there is none asks that domain for its
/// website's icon. Only if that has no icon does it ask the sender's domain, then each parent below the main
/// domain, until a host has one (decisions 0109 and 0131). Each host is asked once, for every domain at or below it, and
/// what it answered is kept until sign-out: the result in the store, the icon in a folder of its own.
@Observable @MainActor
public final class DomainIcons {
    /// Changes when an icon lands on disk or all are removed, so avatars on screen look again.
    private(set) var version = 0

    @ObservationIgnored private let store: MailStore
    @ObservationIgnored private let fetcher: DomainIconFetcher
    /// With none, no logo is looked up and nothing is kept of one.
    @ObservationIgnored private let logoRecords: (any CompanyLogoRecords)?
    /// The remote images' cache type on another folder, with a file per host and no limit: an evicted icon would
    /// never be asked for again.
    @ObservationIgnored let cache: RemoteImageCache
    /// The domains that never show an icon. With no list, none does.
    @ObservationIgnored private let sharedMailboxes: SharedMailboxDomains?
    @ObservationIgnored private let isOnline: @Sendable () async -> Bool
    @ObservationIgnored private let now: @Sendable () -> Date
    /// The walks under way, by the domain each began at, at most `limit` at once, and the domains waiting for a place,
    /// in order. One thread can hold mail from many domains.
    @ObservationIgnored private var walks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var waiting: [String] = []
    private static let limit = 3
    /// The hosts being asked, each for every walk that comes to it meanwhile.
    @ObservationIgnored private var requests: [String: Task<Level, any Error>] = [:]
    /// The same for the main domains whose logo is being looked up.
    @ObservationIgnored private var logoRequests: [String: Task<Logo, any Error>] = [:]
    /// Icons read from disk already, by the sender's domain and by the host that gave them, and logos likewise.
    @ObservationIgnored private let inMemory = NSCache<NSString, CGImage>()

    public convenience init(
        store: MailStore, fetcher: DomainIconFetcher, logoRecords: (any CompanyLogoRecords)? = nil, folder: URL,
        isOnline: @escaping @Sendable () async -> Bool
    ) {
        self.init(store: store, fetcher: fetcher, logoRecords: logoRecords, folder: folder, sharedMailboxes: .bundled,
                  isOnline: isOnline)
    }

    init(store: MailStore, fetcher: DomainIconFetcher, logoRecords: (any CompanyLogoRecords)? = nil, folder: URL,
         sharedMailboxes: SharedMailboxDomains? = .bundled,
         isOnline: @escaping @Sendable () async -> Bool, now: @escaping @Sendable () -> Date = { .now }) {
        self.store = store
        self.fetcher = fetcher
        self.logoRecords = logoRecords
        cache = RemoteImageCache(folder: folder, limit: .max)
        self.sharedMailboxes = sharedMailboxes
        self.isOnline = isOnline
        self.now = now
    }

    // MARK: Asking

    /// The user has opened verified mail from `domains`, which the store has recorded: looks for the icon of each that
    /// isn't settled yet. The one thing that starts a request.
    public func opened(_ domains: Set<String>) {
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
        /// Nil for an earlier walk's request: an answer in this walk says nothing of the network then.
        case notFound(claimedAt: Date?)
        /// The network or the host failed, now or within the last day.
        case unreached
    }

    /// What the lookup of a main domain's logo got.
    private enum Logo {
        /// A logo, now or from the store.
        case found, kept
        /// None the app can show, or that isn't known yet.
        case none
    }

    /// Whether the walk for `domain` found a picture. Offline, nothing is asked or noted, so the next open tries.
    /// `generation` is the cache's as the mail was opened, which sign-out moves on.
    nonisolated private func walk(from domain: String, generation: Int) async -> Bool {
        guard await isOnline(), !Task.isCancelled else { return false }
        let date = now(), hosts = fetcher.hosts(for: domain)
        do {
            guard let mainDomain = hosts.first else { return false }
            // First, and also where an icon has settled the domain, since the logo shows in its place.
            switch try await logo(of: mainDomain, from: domain, at: date, generation: generation) {
            case .found: return true
            case .kept: return false
            case .none: break
            }
            guard cache.generation == generation, !Task.isCancelled,
                  try store.claimIconRequest(domain: domain, at: date) else { return false }
            // The hosts DNS didn't find, until an answer in this walk shows that the network works, so they don't exist.
            var notFound: [(host: String, claimedAt: Date)] = []
            var networkWorks = false, allReached = true
            for host in hosts {
                let level = try await level(at: host, from: domain, claimedAt: date, generation: generation)
                guard cache.generation == generation, !Task.isCancelled else { return false }
                var hasIcon = false
                switch level {
                case .answered(let result, let isNew):
                    hasIcon = result == .icon
                    if isNew { networkWorks = true }
                case .notFound(let claimedAt?):
                    notFound.append((host, claimedAt))
                case .notFound(nil): allReached = false
                case .unreached:
                    // The main domain comes first. It may have an icon, so no host below it is asked meanwhile.
                    if host == mainDomain { return false }
                    allReached = false
                }
                if networkWorks {
                    for missing in notFound {
                        try store.recordIconAnswer(.noIcon, host: missing.host, claimedAt: missing.claimedAt)
                    }
                    notFound = []
                }
                if hasIcon {
                    try store.recordIconResult(.icon, domain: domain, host: host, claimedAt: date)
                    return true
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
        case .notFound: return .notFound(claimedAt: nil)
        case .refused: return .unreached
        case .claimed: break
        }
        let icon: Data?
        do {
            icon = try await fetcher.icon(for: host)
        } catch DomainIconFetcher.NoAnswer.notFound {
            try store.recordIconAnswer(.notFound, host: host, claimedAt: claimedAt)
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

    /// The logo of `mainDomain`: looks it up, unless that is settled or another walk is at it now.
    private func logo(of mainDomain: String, from domain: String, at date: Date, generation: Int) async throws -> Logo {
        guard let logoRecords else { return .none }
        if let request = logoRequests[mainDomain] { return try await request.value }
        let request = Task {
            try await lookUpLogo(of: mainDomain, in: logoRecords, from: domain, at: date, generation: generation)
        }
        logoRequests[mainDomain] = request
        defer { if logoRequests[mainDomain] == request { logoRequests[mainDomain] = nil } }
        return try await request.value
    }

    /// Looks the logo up if the store allows it, and keeps it and the answer. A record that can't be read or a file that
    /// can't be reached keeps nothing, and doesn't hold up the icon. Throws when the walk should end.
    nonisolated private func lookUpLogo(
        of mainDomain: String, in records: any CompanyLogoRecords, from domain: String, at date: Date, generation: Int
    ) async throws -> Logo {
        switch try store.claimLogo(mainDomain: mainDomain, forMailFrom: domain, at: date) {
        case .answered(let hasLogo): return hasLogo ? .kept : .none
        case .refused: return .none
        case .claimed: break
        }
        var logo: Data?
        do {
            if let url = try await records.logoURL(for: mainDomain) {
                try Task.checkCancellation()
                logo = try await fetcher.logo(at: url)
            }
        } catch DomainIconFetcher.NoAnswer.offline {
            throw DomainIconFetcher.NoAnswer.offline
        } catch {
            try Task.checkCancellation()
            log(error)
            return .none
        }
        if let logo {
            try await cache.store(logo, mimeType: "image/png", at: Self.logoFileURL(mainDomain), generation: generation)
        }
        guard cache.generation == generation, !Task.isCancelled else { throw CancellationError() }
        try store.recordLogoAnswer(hasLogo: logo != nil, mainDomain: mainDomain, claimedAt: date)
        return logo == nil ? .none : .found
    }

    /// Leaves the domain out of the log: it says whose mail was opened.
    nonisolated private func log(_ error: any Error) {
        Logger(subsystem: "dev.kylejs.pillar", category: "mail")
            .notice("no domain icon: \(String(describing: type(of: error)), privacy: .public)")
    }

    // MARK: Showing

    /// The logo if it has been read from disk already, for a view's first frame.
    func logoInMemory(for domain: String) -> CGImage? { inMemory.object(forKey: "logo \(domain)" as NSString) }

    /// The logo that the main domain of `domain` publishes, if the phone holds it, whether or not mail from `domain` was
    /// opened (decision 0135). Read from disk off the main thread. Nil for a shared mailbox's domain, as in `icon(for:)`.
    func logo(for domain: String) async -> CGImage? {
        if let image = logoInMemory(for: domain) { return image }
        guard sharedMailboxes?.contains(domain) == false else { return nil }
        let generation = cache.generation
        guard let main = await mainDomainWithLogo(for: domain) else { return nil }
        var image = logoInMemory(for: main)
        if image == nil { image = await picture(in: Self.logoFileURL(main), generation: generation) }
        guard let image, cache.generation == generation else { return nil }
        for name in [main, domain] { inMemory.setObject(image, forKey: "logo \(name)" as NSString) }
        return image
    }

    /// The main domain of `domain`, if it has a logo.
    nonisolated private func mainDomainWithLogo(for domain: String) async -> String? {
        guard let main = fetcher.hosts(for: domain).first, (try? store.hasLogo(mainDomain: main)) == true
        else { return nil }
        return main
    }

    /// The icon if it has been read from disk already, for a view's first frame.
    func iconInMemory(for domain: String) -> CGImage? { inMemory.object(forKey: domain as NSString) }

    /// The icon the walk for `domain` ended at, or else its main domain's, whether or not its own mail was opened
    /// (decision 0131). Read from disk off the main thread. Nil when the phone holds neither, and for a shared mailbox's
    /// domain, whatever the company above it has.
    func icon(for domain: String) async -> CGImage? {
        if let image = iconInMemory(for: domain) { return image }
        guard sharedMailboxes?.contains(domain) == false else { return nil }
        let generation = cache.generation
        var image: CGImage?
        if let host = await iconHost(for: domain) { image = await icon(at: host, generation: generation) }
        if image == nil, let host = await mainDomainWithIcon(for: domain) {
            image = await icon(at: host, generation: generation)
        }
        guard let image, cache.generation == generation else { return nil }
        inMemory.setObject(image, forKey: domain as NSString)
        return image
    }

    nonisolated private func iconHost(for domain: String) async -> String? { try? store.iconHost(for: domain) }

    /// The main domain of `domain`, if it has given an icon.
    nonisolated private func mainDomainWithIcon(for domain: String) async -> String? {
        guard let main = fetcher.hosts(for: domain).first, (try? store.hasIcon(host: main)) == true else { return nil }
        return main
    }

    /// The icon `host` gave: one image, whichever domains show it.
    private func icon(at host: String, generation: Int) async -> CGImage? {
        let key = "host \(host)" as NSString
        if let image = inMemory.object(forKey: key) { return image }
        guard let image = await picture(in: Self.fileURL(host), generation: generation),
              cache.generation == generation else { return nil }
        inMemory.setObject(image, forKey: key)
        return image
    }

    private func picture(in file: URL, generation: Int) async -> CGImage? {
        guard let file = await cache.image(at: file, generation: generation) else { return nil }
        return await Self.decode(file.data)
    }

    /// Off the main thread, and whole, so that drawing it decodes nothing.
    nonisolated private static func decode(_ data: Data) async -> CGImage? {
        CGImageSourceCreateWithData(data as CFData, nil).flatMap {
            CGImageSourceCreateImageAtIndex($0, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        }
    }

    /// The URL that names a host's file in the cache. It is never requested.
    nonisolated private static func fileURL(_ host: String) -> URL {
        var url = URLComponents()
        url.scheme = "https"
        url.host = host
        return url.url ?? URL(filePath: "/")
    }

    /// The same for a main domain's logo, beside the icon of the host with its name.
    nonisolated private static func logoFileURL(_ mainDomain: String) -> URL {
        fileURL(mainDomain).appending(path: "logo")
    }

    // MARK: Sign-out

    /// Stops every walk under way or waiting, and their requests.
    public func cancelRequests() {
        waiting = []
        for walk in walks.values { walk.cancel() }
        for request in requests.values { request.cancel() }
        for request in logoRequests.values { request.cancel() }
        walks = [:]
        requests = [:]
        logoRequests = [:]
    }

    /// With the store erased: removes every icon. A request that ends later keeps nothing.
    public func removeAll() async throws {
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
    @Entry public var domainIcons: DomainIcons?
}
