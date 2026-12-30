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
    /// The URL of the logo that the record of `mainDomain` names, or nil if its record names none. Throws `NoAnswer.notFound`
    /// if DNS says there is no record, which is also how a failing DNS server looks, and another error if it can't tell.
    func logoURL(for mainDomain: String) async throws -> URL?
}

/// The pictures of the companies whose verified mail is in the inbox or was opened (decisions 0106 and 0157). For mail in
/// the inbox, it looks for the logo the company's main domain publishes (decision 0135), and if there is none asks that
/// domain for its website's icon: at the two usual paths, and if there is none, the one its home page names (decision 0161).
/// It asks nothing below that domain. After an open, a walk does the same, and only if the main domain has no icon asks the
/// sender's domain, then each parent below the main domain, until a host has one (decisions 0109 and 0131). Each host is
/// asked once, for every domain at or below it, and what it answered is kept until sign-out: the result in the store, the
/// icon in a folder of its own. Only a main domain that gave no picture is looked up again for mail in the inbox, 30 days
/// later (decision 0174), and one whose home page gave a small icon that may come larger, on three days at most (decision 0179).
@Observable @MainActor
public final class DomainIcons {
    /// Changes when an icon lands on disk or all are removed, so avatars on screen look again.
    private(set) var version = 0 {
        didSet { changes.send() }
    }
    @ObservationIgnored let changes = AvatarChanges()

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
    /// Times how long the app is away. Unlike `now`, nobody can set it back, and it goes on while the phone sleeps.
    @ObservationIgnored private let instant: @Sendable () -> ContinuousClock.Instant
    /// The walks under way, by the domain each began at, at most `limit` at once, and the domains waiting for a place,
    /// in order. One thread can hold mail from many domains.
    @ObservationIgnored private var walks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var waiting: [String] = []
    private static let limit = 3
    /// Whether the app is in use. No lookup for mail in the inbox starts while it isn't: those that wait start once it is.
    /// One under way ends.
    @ObservationIgnored public var isActive = false {
        didSet {
            if isActive {
                if hasBeenAway { absences += 1 }
                leftAt = nil
                startInboxLookups()
            } else if oldValue {
                leftAt = instant()
            }
        }
    }
    /// When the app left use, if it is out of it, and how many times it has been away for `awayLimit` or longer. The system
    /// may suspend the app then, which nothing tells it (decision 0170).
    @ObservationIgnored private var leftAt: ContinuousClock.Instant?
    @ObservationIgnored private var absences = 0
    /// A lookup that ends sooner after the app is left counts as any other.
    private static let awayLimit = Duration.seconds(5)
    /// Set from `cancelRequests()` until `removeAll()` ends. Nothing starts meanwhile, though the mail may still be stored.
    @ObservationIgnored private var isStopped = false
    /// Set until the inbox is read for a call of `inboxChanged()`.
    @ObservationIgnored private var inboxOwed = false
    @ObservationIgnored private var inboxRead: Task<Void, Never>?
    /// The companies in the inbox still to look up, newest mail first, as it was last read, and the lookups under way, by
    /// main domain. The list may be out of date by the time a company's turn comes: the store then decides whether it may
    /// still be asked.
    @ObservationIgnored private var inboxWaiting: [InboxCompany] = []
    @ObservationIgnored private var inboxLookups: [String: Task<Void, Never>] = [:]
    /// The hosts being asked, each for every walk that comes to it meanwhile.
    @ObservationIgnored private var requests: [String: Task<Reply<Level>, any Error>] = [:]
    /// The same for the main domains whose home page is being asked.
    @ObservationIgnored private var pageRequests: [String: Task<Reply<Level>, any Error>] = [:]
    /// The same for the main domains whose logo is being looked up.
    @ObservationIgnored private var logoRequests: [String: Task<Reply<Logo>, any Error>] = [:]
    #if DEBUG
    /// For tests: told as a lookup waits for a request that another made, and awaited before a refusal leaves its request.
    @ObservationIgnored var onJoin: (() -> Void)?
    @ObservationIgnored var beforeRefusal: (() async -> Void)?
    #endif
    /// The main domains being asked for a larger icon than the one kept.
    @ObservationIgnored private var largerIconLookups: Set<String> = []
    /// Icons read from disk already, by the host that gave them, and logos by the sender's domain and by its main domain. Each
    /// is as the circle shows it (`TilePicture`).
    @ObservationIgnored private let inMemory = NSCache<NSString, CGImage>()
    /// The host whose icon each sender's domain shows, for the domains whose icon has been read.
    @ObservationIgnored private var shownHosts: [String: String] = [:]
    /// How many icons took the place of another. One read from disk meanwhile may be the old one.
    @ObservationIgnored private var replacements = 0
    /// The pictures being read from disk, by file, each for every row that needs it meanwhile, with the cache's generation.
    @ObservationIgnored private var reads: [URL: (generation: Int, picture: Task<CGImage?, Never>)] = [:]

    public convenience init(
        store: MailStore, fetcher: DomainIconFetcher, logoRecords: (any CompanyLogoRecords)? = nil, folder: URL,
        isOnline: @escaping @Sendable () async -> Bool
    ) {
        self.init(store: store, fetcher: fetcher, logoRecords: logoRecords, folder: folder, sharedMailboxes: .bundled,
                  isOnline: isOnline)
    }

    init(store: MailStore, fetcher: DomainIconFetcher, logoRecords: (any CompanyLogoRecords)? = nil, folder: URL,
         sharedMailboxes: SharedMailboxDomains? = .bundled,
         instant: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
         isOnline: @escaping @Sendable () async -> Bool, now: @escaping @Sendable () -> Date = { .now }) {
        self.store = store
        self.fetcher = fetcher
        self.logoRecords = logoRecords
        cache = RemoteImageCache(folder: folder, limit: .max)
        self.sharedMailboxes = sharedMailboxes
        self.isOnline = isOnline
        self.now = now
        self.instant = instant
    }

    // MARK: Asking

    /// The user has opened verified mail from `domains`, which the store has recorded: looks for the icon of each that
    /// isn't settled yet. This and `inboxChanged()` are all that starts a request. It never waits for a place that a lookup
    /// for the inbox has.
    public func opened(_ domains: Set<String>) {
        for domain in domains where walks[domain] == nil && !waiting.contains(domain) { waiting.append(domain) }
        startWaiting()
    }

    private func startWaiting() {
        guard !isStopped else { return }
        while walks.count < Self.limit, !waiting.isEmpty {
            let domain = waiting.removeFirst(), generation = cache.generation
            walks[domain] = Task {
                let found = await walk(from: domain, generation: generation)
                guard cache.generation == generation, !Task.isCancelled else { return }
                walks[domain] = nil
                if found { version += 1 }
                startWaiting()
                startInboxLookups()
            }
        }
    }

    /// A company whose verified mail is in the inbox, by its main domain, with that mail.
    private struct InboxCompany {
        let mainDomain: String
        let messageID: String
    }

    /// The inbox may hold mail newly known to be verified, as after a sync: looks up the main domain of each company in it
    /// that isn't settled yet, newest mail first (decision 0157). Returns at once.
    public func inboxChanged() {
        inboxOwed = true
        startInboxLookups()
    }

    /// Reads the inbox if that is owed, and starts what waits, at most `limit` at once with the walks of opened mail.
    private func startInboxLookups() {
        guard isActive, !isStopped else { return }
        let generation = cache.generation
        if inboxOwed, inboxRead == nil {
            inboxOwed = false
            // At GRDB's own priority (decision 0065).
            inboxRead = Task(priority: .userInitiated) {
                let companies = await unsettledInboxCompanies()
                guard cache.generation == generation, !Task.isCancelled else { return }
                inboxRead = nil
                inboxWaiting = companies
                startInboxLookups()
            }
        }
        // While the inbox is read, the list is the one from before, whose order may be old. One being looked up now stays on
        // the list: that lookup may be refused for a message that has gone, while this one names another.
        while inboxRead == nil, walks.count + inboxLookups.count < Self.limit,
              let next = inboxWaiting.firstIndex(where: { inboxLookups[$0.mainDomain] == nil }) {
            let company = inboxWaiting.remove(at: next)
            inboxLookups[company.mainDomain] = Task(priority: .userInitiated) {
                let found = await lookUp(company, generation: generation)
                guard cache.generation == generation, !Task.isCancelled else { return }
                inboxLookups[company.mainDomain] = nil
                if found { version += 1 }
                startInboxLookups()
            }
        }
    }

    /// The companies in the inbox that may be asked now, each once. None offline, so nothing is noted then: the next sync
    /// tries again. None without the list of shared mailboxes, nor without the Public Suffix List, which gives no domain
    /// a main one.
    nonisolated private func unsettledInboxCompanies() async -> [InboxCompany] {
        guard let sharedMailboxes, await isOnline() else { return [] }
        do {
            var messages: [String: String] = [:], mainDomains: [String] = []
            for sender in try await store.verifiedInboxSenders() where !sharedMailboxes.contains(sender.domain) {
                guard let main = fetcher.hostBeforeAnOpen(for: sender.domain), messages[main] == nil else { continue }
                messages[main] = sender.messageID
                mainDomains.append(main)
            }
            return try await store.unsettledMainDomains(mainDomains, forLogos: logoRecords != nil, at: now())
                .compactMap { main in messages[main].map { InboxCompany(mainDomain: main, messageID: $0) } }
        } catch {
            log(error)
            return []
        }
    }

    /// Whether `company`'s main domain gave a picture now: its logo, or else its icon. Asks nothing below that domain.
    /// Offline, nothing is asked or noted. `company` comes from a list that may be old, so the store decides here, and again
    /// before each request, whether its mail still allows one.
    nonisolated private func lookUp(_ company: InboxCompany, generation: Int) async -> Bool {
        guard await isOnline(), await mayStartInboxLookup(), !Task.isCancelled else { return false }
        let date = now(), start = await absences
        do {
            let time = try store.claimInboxLookup(
                company.mainDomain, forInboxMessage: company.messageID, forLogos: logoRecords != nil, at: date)
            let cause = Cause.inInbox(messageID: company.messageID, asksAgainUpTo: time ?? .distantPast)
            guard time != nil else {
                _ = try await lookForLargerIcon(of: company.mainDomain, for: cause, at: date, generation: generation)
                return false
            }
            var logo = try await logo(of: company.mainDomain, for: cause, at: date, generation: generation)
            switch logo {
            case .found: return true
            case .kept: return false
            case .none, .noRecord, .unknown: break
            }
            guard cache.generation == generation, !Task.isCancelled else { return false }
            // It has an icon, and only its logo was due (decision 0180), which would show in the icon's place.
            if try await lookForLargerIcon(of: company.mainDomain, for: cause, at: date, generation: generation) { return false }
            var level = try await level(at: company.mainDomain, for: cause, claimedAt: date, generation: generation)
            if case .answered(let result, let isNew) = level {
                if isNew { try await siteAnswered(company.mainDomain, settling: &logo, since: start) }
                if result == .noIcon {
                    level = try await homePage(
                        of: company.mainDomain, hasAnswered: isNew, logo: logo, for: cause, claimedAt: date,
                        generation: generation) ?? level
                }
            }
            if case .answered(let result, isNew: true) = level {
                try await siteAnswered(company.mainDomain, settling: &logo, since: start)
                return result == .icon
            }
        } catch {
            log(error)
        }
        return false
    }

    /// Whether the app is still in use. If not, the inbox is read again once it is, for the company that isn't asked now.
    private func mayStartInboxLookup() -> Bool {
        if !isActive { inboxOwed = true }
        return isActive
    }

    private var hasBeenAway: Bool { leftAt.map { instant() - $0 >= Self.awayLimit } ?? false }

    /// Whether the app may have been suspended since `absences` was `count`. If so, "none" may come from a request that was
    /// cut off, or be judged by a network that has changed since, so it isn't kept.
    private func mayHaveBeenSuspended(since count: Int) -> Bool { absences != count || hasBeenAway }

    /// The mail that leads to a request. The store lets one be claimed only while it holds this, so none is after
    /// sign-out.
    private enum Cause {
        /// The walk of a sender's domain recorded as opened.
        case opened(String)
        /// Verified mail in the inbox, whose lookup asks again for a "none" from `asksAgainUpTo` or before (decision 0174).
        case inInbox(messageID: String, asksAgainUpTo: Date)
    }

    /// Throws when a request of the lookup of `mainDomain` may no longer be made. What a walk asks for stays allowed until
    /// sign-out, which cancels it.
    nonisolated private func checkMayGoOn(_ mainDomain: String, for cause: Cause) throws {
        guard case .inInbox(let messageID, _) = cause else { return }
        guard try store.mayGoOnAsking(mainDomain, forInboxMessage: messageID) else { throw CancellationError() }
    }

    nonisolated private func claim(_ host: String, for cause: Cause, at date: Date) throws -> IconHostClaim {
        switch cause {
        case .opened(let domain): try store.claimIconHost(host, forWalkFrom: domain, claimedAt: date)
        case .inInbox(let messageID, let time):
            try store.claimIconHost(host, forInboxMessage: messageID, at: date, askingAgainUpTo: time)
        }
    }

    nonisolated private func claimLogo(of mainDomain: String, for cause: Cause, at date: Date) throws -> LogoClaim {
        switch cause {
        case .opened(let domain): try store.claimLogo(mainDomain: mainDomain, forMailFrom: domain, at: date)
        case .inInbox(let messageID, let time):
            try store.claimLogo(mainDomain: mainDomain, forInboxMessage: messageID, at: date, askingAgainUpTo: time)
        }
    }

    /// Off the main thread, though what calls it is on it.
    nonisolated private func claimLargerIcon(of mainDomain: String, for cause: Cause, at date: Date) async throws -> Bool {
        switch cause {
        case .opened(let domain): try store.claimLargerIcon(of: mainDomain, forMailFrom: domain, at: date)
        case .inInbox(let messageID, _): try store.claimLargerIcon(of: mainDomain, forInboxMessage: messageID, at: date)
        }
    }

    /// The same, once such a lookup is over.
    nonisolated private func endLargerIconLookup(of mainDomain: String) async throws {
        try store.endLargerIconLookup(of: mainDomain)
    }

    nonisolated private func claimHomePage(
        of mainDomain: String, for cause: Cause, at date: Date
    ) throws -> IconHostClaim? {
        switch cause {
        case .opened(let domain): try store.claimHomePage(of: mainDomain, forMailFrom: domain, at: date)
        case .inInbox(let messageID, let time):
            try store.claimHomePage(of: mainDomain, forInboxMessage: messageID, at: date, askingAgainUpTo: time)
        }
    }

    /// What a walk got at one host, or at a main domain's home page.
    private enum Level {
        /// The host's result, and whether it came now rather than from the store.
        case answered(DomainIconResult, isNew: Bool)
        /// DNS found no such host for the request claimed then, which is also how a network without DNS looks.
        /// Nil for an earlier walk's request: an answer in this walk says nothing of the network then.
        case notFound(claimedAt: Date?)
        /// The network or the host failed, now or within the last day.
        case unreached
        /// The same, or DNS didn't find it, for a main domain asked again. That it has no icon, kept from before, stands
        /// (decision 0174).
        case unreachedAgain

        /// What it is to a walk, which goes by a kept answer however old it is.
        var forWalk: Level {
            if case .unreachedAgain = self { return .answered(.noIcon, isNew: false) }
            return self
        }
    }

    /// What a request that several lookups may wait for comes to.
    private enum Reply<Answer: Sendable>: Sendable {
        /// For each of them.
        case answer(Answer)
        /// An answer the store kept, for the lookup that made the request. Nothing was asked, and another's may have to: for
        /// mail in the inbox, a "none" that is old is asked for again.
        case kept(Answer)
        /// Nothing was asked, by the claim of the lookup that made the request. Another's may be granted.
        case refused(Refusal)
    }

    private enum Refusal {
        /// The store's `.refused`.
        case mayNotAsk
        /// The main domain hasn't answered at the usual paths, so its page isn't asked for.
        case pathsUnanswered
    }

    /// What the lookup of a main domain's logo got.
    private enum Logo {
        /// A logo, now or from the store.
        case found, kept
        /// None the app can show, or no source to ask.
        case none
        /// DNS has no record, by the lookup claimed then. Like `Level.notFound`, no answer until the network is known to work,
        /// or until it has been the answer on three days, which the store counts.
        /// `noneFrom` is the time of a "none" kept from before.
        case noRecord(claimedAt: Date, noneFrom: Date?)
        /// Not known yet: it was asked for, now or within the last day, and there was no answer.
        case unknown
    }

    /// A site of the company of `mainDomain` answered in a lookup that got `logo` and began when `absences` was `start`. So
    /// the network works, and if DNS found no record of a logo there is none.
    nonisolated private func siteAnswered(_ mainDomain: String, settling logo: inout Logo, since start: Int) async throws {
        guard case .noRecord(let claimedAt, let noneFrom) = logo, await !mayHaveBeenSuspended(since: start) else { return }
        try store.recordLogoAnswer(hasLogo: false, mainDomain: mainDomain, claimedAt: claimedAt, noneFrom: noneFrom)
        logo = .none
    }

    /// Whether the walk for `domain` found a picture. Offline, nothing is asked or noted, so the next open tries.
    /// `generation` is the cache's as the mail was opened, which sign-out moves on.
    nonisolated private func walk(from domain: String, generation: Int) async -> Bool {
        guard await isOnline(), !Task.isCancelled else { return false }
        let date = now(), start = await absences, hosts = fetcher.hosts(for: domain)
        do {
            guard let mainDomain = hosts.first else { return false }
            // First, and also where an icon has settled the domain, since the logo shows in its place.
            var logo = try await logo(of: mainDomain, for: .opened(domain), at: date, generation: generation)
            switch logo {
            case .found: return true
            case .kept: return false
            case .none, .noRecord, .unknown: break
            }
            guard cache.generation == generation, !Task.isCancelled else { return false }
            _ = try await lookForLargerIcon(of: mainDomain, for: .opened(domain), at: date, generation: generation)
            // A main domain with no icon at the paths, kept from before. Its page is asked for also where a walk has settled
            // the sender's domain, which many had before the app read pages.
            var page = try await homePage(
                of: mainDomain, hasAnswered: false, logo: logo, for: .opened(domain), claimedAt: date, generation: generation
            )?.forWalk
            var foundNow = false
            if case .answered(let result, isNew: true) = page {
                try await siteAnswered(mainDomain, settling: &logo, since: start)
                foundNow = result == .icon
            }
            guard cache.generation == generation, !Task.isCancelled,
                  try store.claimIconRequest(domain: domain, at: date) else { return foundNow }
            // The hosts DNS didn't find, until an answer in this walk shows that the network works, so they don't exist. The
            // main domain may be one for its page alone.
            var notFound: [(host: String, claimedAt: Date, isPage: Bool)] = []
            var networkWorks = false, allReached = true
            for host in hosts {
                var level = try await level(at: host, for: .opened(domain), claimedAt: date, generation: generation).forWalk
                var isPage = false
                if host == mainDomain, case .answered(.noIcon, let isNew) = level {
                    if isNew {
                        networkWorks = true
                        try await siteAnswered(mainDomain, settling: &logo, since: start)
                    }
                    if page == nil {
                        page = try await homePage(
                            of: mainDomain, hasAnswered: isNew, logo: logo, for: .opened(domain), claimedAt: date,
                            generation: generation)?.forWalk
                    }
                    if let page { (level, isPage) = (page, true) }
                }
                guard cache.generation == generation, !Task.isCancelled else { return false }
                var hasIcon = false
                switch level {
                case .answered(let result, let isNew):
                    hasIcon = result == .icon
                    if isNew { networkWorks = true }
                case .notFound(let claimedAt?):
                    notFound.append((host, claimedAt, isPage))
                case .notFound(nil): allReached = false
                case .unreached, .unreachedAgain:
                    // The main domain comes first. It may have an icon, or its page may name one, so no host below it is
                    // asked meanwhile.
                    if host == mainDomain { return false }
                    allReached = false
                }
                if networkWorks, await !mayHaveBeenSuspended(since: start) {
                    for missing in notFound {
                        if missing.isPage {
                            try store.recordHomePageAnswer(.noIcon, mainDomain: missing.host, claimedAt: missing.claimedAt)
                        } else {
                            try store.recordMissingHost(missing.host, claimedAt: missing.claimedAt)
                        }
                    }
                    notFound = []
                    try await siteAnswered(mainDomain, settling: &logo, since: start)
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

    /// What `host` gives at the usual paths: asks it, unless it has answered or is being asked now.
    private func level(at host: String, for cause: Cause, claimedAt: Date, generation: Int) async throws -> Level {
        let reply = try await once(host, in: \.requests) { [self] in
            try await answer(
                of: host, to: claim(host, for: cause, at: claimedAt), claimedAt: claimedAt, generation: generation
            ) {
                try await fetcher.icon(for: host) { try checkMayGoOn(host, for: cause) }
            } record: {
                try store.recordIconAnswer($0, host: host, claimedAt: claimedAt, noneFrom: $1)
            }
        }
        return switch reply {
        case .answer(let level), .kept(let level): level
        case .refused: .unreached
        }
    }

    /// What the home page of `mainDomain` gives (decision 0161): asks for it, unless it has answered or is being asked now.
    /// Nil unless the main domain has answered that it has no icon at the usual paths; `hasAnswered` says that it did just
    /// now. The page is only for a company that publishes no logo. So while `logo` is unknown it isn't asked for, until that
    /// has gone on for three days. "No such record" is no logo here, also before it is settled.
    nonisolated private func homePage(
        of mainDomain: String, hasAnswered: Bool, logo: Logo, for cause: Cause, claimedAt: Date, generation: Int
    ) async throws -> Level? {
        // Before the shared request, which a lookup that knows the logo may be about to make.
        if case .unknown = logo, try store.homePageWaitsForLogo(mainDomain: mainDomain) { return .unreached }
        return try await homePage(
            of: mainDomain, hasAnswered: hasAnswered, for: cause, claimedAt: claimedAt, generation: generation)
    }

    private func homePage(
        of mainDomain: String, hasAnswered: Bool, for cause: Cause, claimedAt: Date, generation: Int
    ) async throws -> Level? {
        let reply = try await once(mainDomain, in: \.pageRequests) { [self] in
            guard let claim = try claimHomePage(of: mainDomain, for: cause, at: claimedAt)
            else { return .refused(.pathsUnanswered) }
            let start = await absences
            var mayBeLarger = false
            return try await answer(of: mainDomain, to: claim, claimedAt: claimedAt, generation: generation) {
                do {
                    let icon = try await iconNamedByHomePage(of: mainDomain, hasAnswered: hasAnswered, for: cause)
                    if let icon { mayBeLarger = await isWorthAskingAgain(for: icon, since: start) }
                    return icon?.data
                } catch let error as DomainIconFetcher.NoAnswer where error == .namedIconFailed {
                    try Task.checkCancellation()
                    guard await !mayHaveBeenSuspended(since: start) else { throw error }
                    // On the third such day the page counts as naming none, so that it isn't asked for each day for good and
                    // the hosts below have their turn.
                    guard try store.recordNamedIconFailure(mainDomain: mainDomain, claimedAt: claimedAt) else { throw error }
                    return nil
                }
            } record: {
                try store.recordHomePageAnswer(
                    $0, mainDomain: mainDomain, claimedAt: claimedAt, noneFrom: $1, mayBeLarger: mayBeLarger)
            }
        }
        return switch reply {
        case .answer(let level), .kept(let level): level
        case .refused(.mayNotAsk): .unreached
        case .refused(.pathsUnanswered): nil
        }
    }

    nonisolated private func iconNamedByHomePage(
        of mainDomain: String, hasAnswered: Bool, for cause: Cause
    ) async throws -> DomainIconFetcher.NamedIcon? {
        try await fetcher.iconNamedByHomePage(of: mainDomain, hasAnswered: hasAnswered) {
            try checkMayGoOn(mainDomain, for: cause)
        }
    }

    /// Whether `icon`, from a request made when `absences` was `start`, is smaller than an avatar needs only because the larger
    /// size got no answer. A "no" counts as none too if the app may have been suspended meanwhile.
    private func isWorthAskingAgain(for icon: DomainIconFetcher.NamedIcon, since start: Int) -> Bool {
        guard let size = DomainIconImage.size(of: icon.data), max(size.width, size.height) < DomainIconImage.keptSide
        else { return false }
        return switch icon.largerSize {
        case .settled: false
        case .refused: mayHaveBeenSuspended(since: start)
        case .unanswered: true
        }
    }

    /// Asks the home page of `mainDomain` again, if the store says that its icon may come larger (decision 0179) and it is
    /// smaller than an avatar needs. Only a larger one takes its place, and tells the avatars on screen. Whatever else comes of
    /// it, the icon stays and no answer is noted. Returns whether the store allowed it. The site's answer ends it. If it got
    /// none, or the app may have been suspended, it can be made again on another day, as long as the store has tries left.
    private func lookForLargerIcon(
        of mainDomain: String, for cause: Cause, at date: Date, generation: Int
    ) async throws -> Bool {
        guard largerIconLookups.insert(mainDomain).inserted else { return false }
        defer { largerIconLookups.remove(mainDomain) }
        guard try await claimLargerIcon(of: mainDomain, for: cause, at: date) else { return false }
        let start = absences, file = Self.fileURL(mainDomain)
        if let kept = await cache.knownDimensions(for: [file], generation: generation)[file],
           max(kept.width, kept.height) < DomainIconImage.keptSide {
            do {
                let icon = try await iconNamedByHomePage(of: mainDomain, hasAnswered: false, for: cause)
                if let icon, let size = DomainIconImage.size(of: icon.data),
                   size.width * size.height > kept.width * kept.height {
                    try await cache.store(icon.data, mimeType: "image/png", at: file, generation: generation)
                    guard cache.generation == generation, !Task.isCancelled else { throw CancellationError() }
                    replacements += 1
                    reads[file] = nil
                    inMemory.removeObject(forKey: Self.iconKey(mainDomain))
                    version += 1
                }
                let isOwed = icon.map { isWorthAskingAgain(for: $0, since: start) } ?? mayHaveBeenSuspended(since: start)
                if isOwed { return true }
            } catch {
                try Task.checkCancellation()
                log(error)
                return true
            }
        }
        try await endLargerIconLookup(of: mainDomain)
        return true
    }

    /// What `ask` gives for `host`, or the answer of the same request if one is under way. A refusal or a kept answer is always
    /// the caller's own: after another's, it asks for itself.
    private func once<Answer: Sendable>(
        _ host: String,
        in requests: ReferenceWritableKeyPath<DomainIcons, [String: Task<Reply<Answer>, any Error>]>,
        _ ask: @escaping @Sendable () async throws -> Reply<Answer>
    ) async throws -> Reply<Answer> {
        /// Gives the request's place up, unless it is a later request's by now, as after a sign-out.
        func end(_ request: Task<Reply<Answer>, any Error>) {
            if self[keyPath: requests][host] == request { self[keyPath: requests][host] = nil }
        }
        while let request = self[keyPath: requests][host] {
            #if DEBUG
            onJoin?()
            #endif
            if case .answer(let answer) = try await request.value { return .answer(answer) }
            // Its maker may not have come back to do so.
            end(request)
        }
        // Sign-out may have come since the caller last looked, and it can't cancel a request that is made after it.
        try Task.checkCancellation()
        let request = Task {
            let reply = try await ask()
            #if DEBUG
            if case .refused = reply { await beforeRefusal?() }
            #endif
            return reply
        }
        self[keyPath: requests][host] = request
        defer { end(request) }
        return try await request.value
    }

    /// Asks `host` with `fetch` if `claim` allows it, and keeps its icon and, with `record`, its answer, which also gets the
    /// time of the "none" that the answer replaces. Throws when the walk should end.
    nonisolated private func answer(
        of host: String, to claim: IconHostClaim, claimedAt: Date, generation: Int,
        fetch: () async throws -> Data?, record: (DomainIconResult, Date?) throws -> Void
    ) async throws -> Reply<Level> {
        let noneFrom: Date?
        switch claim {
        case .answered(let result): return .kept(.answered(result, isNew: false))
        case .notFound: return .kept(.notFound(claimedAt: nil))
        case .refused: return .refused(.mayNotAsk)
        case .claimed: noneFrom = nil
        case .claimedAgain(let time): noneFrom = time
        }
        let unreached = noneFrom == nil ? Level.unreached : .unreachedAgain
        let start = await absences, icon: Data?
        do {
            icon = try await fetch()
            if icon == nil, await mayHaveBeenSuspended(since: start) { throw DomainIconFetcher.NoAnswer.failed }
        } catch DomainIconFetcher.NoAnswer.notFound {
            guard noneFrom == nil, await !mayHaveBeenSuspended(since: start) else { return .answer(unreached) }
            try record(.notFound, nil)
            return .answer(.notFound(claimedAt: claimedAt))
        } catch DomainIconFetcher.NoAnswer.offline {
            throw DomainIconFetcher.NoAnswer.offline
        } catch {
            try Task.checkCancellation()
            log(error)
            return .answer(unreached)
        }
        if let icon {
            try await cache.store(icon, mimeType: "image/png", at: Self.fileURL(host), generation: generation)
        }
        guard cache.generation == generation, !Task.isCancelled else { throw CancellationError() }
        let result = icon == nil ? DomainIconResult.noIcon : .icon
        try record(result, noneFrom)
        return .answer(.answered(result, isNew: true))
    }

    /// The logo of `mainDomain`: looks it up, unless that is settled or it is being looked up now.
    private func logo(of mainDomain: String, for cause: Cause, at date: Date, generation: Int) async throws -> Logo {
        guard let logoRecords else { return .none }
        let reply = try await once(mainDomain, in: \.logoRequests) { [self] in
            try await lookUpLogo(of: mainDomain, in: logoRecords, for: cause, at: date, generation: generation)
        }
        return switch reply {
        case .answer(let logo), .kept(let logo): logo
        case .refused: .unknown
        }
    }

    /// Looks the logo up if the store allows it, and keeps it and the answer. A record that can't be read or a file that
    /// can't be reached keeps nothing, and doesn't hold up the icon. If the main domain was kept as having no logo, it still is
    /// then. Throws when the walk should end.
    nonisolated private func lookUpLogo(
        of mainDomain: String, in records: any CompanyLogoRecords, for cause: Cause, at date: Date, generation: Int
    ) async throws -> Reply<Logo> {
        let noneFrom: Date?
        switch try claimLogo(of: mainDomain, for: cause, at: date) {
        case .answered(let hasLogo): return .kept(hasLogo ? .kept : .none)
        case .refused: return .refused(.mayNotAsk)
        case .claimed: noneFrom = nil
        case .claimedAgain(let time): noneFrom = time
        }
        let start = await absences
        var logo: Data?
        do {
            let url: URL?
            do {
                url = try await records.logoURL(for: mainDomain)
            } catch DomainIconFetcher.NoAnswer.notFound {
                // With no connection, the system's resolver says that there is no record.
                guard await isOnline() else { throw DomainIconFetcher.NoAnswer.offline }
                guard await !mayHaveBeenSuspended(since: start) else { throw DomainIconFetcher.NoAnswer.failed }
                guard cache.generation == generation, !Task.isCancelled else { throw CancellationError() }
                try store.recordNoLogoRecord(mainDomain: mainDomain, claimedAt: date)
                return .answer(.noRecord(claimedAt: date, noneFrom: noneFrom))
            }
            if let url {
                try Task.checkCancellation()
                logo = try await fetcher.logo(at: url) { try checkMayGoOn(mainDomain, for: cause) }
            }
            if logo == nil, await mayHaveBeenSuspended(since: start) { throw DomainIconFetcher.NoAnswer.failed }
        } catch DomainIconFetcher.NoAnswer.offline {
            throw DomainIconFetcher.NoAnswer.offline
        } catch {
            try Task.checkCancellation()
            log(error)
            // The mail that led here may no longer ask, which says nothing of the logo.
            if !(error is CancellationError) { try store.recordNoLogoAnswer(mainDomain: mainDomain, claimedAt: date) }
            return .answer(noneFrom == nil ? .unknown : .none)
        }
        if let logo {
            try await cache.store(logo, mimeType: "image/png", at: Self.logoFileURL(mainDomain), generation: generation)
        }
        guard cache.generation == generation, !Task.isCancelled else { throw CancellationError() }
        try store.recordLogoAnswer(hasLogo: logo != nil, mainDomain: mainDomain, claimedAt: date, noneFrom: noneFrom)
        return .answer(logo == nil ? .none : .found)
    }

    /// Leaves the domain out of the log: it says who writes to the user.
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
    func iconInMemory(for domain: String) -> CGImage? {
        shownHosts[domain].flatMap { inMemory.object(forKey: Self.iconKey($0)) }
    }

    private static func iconKey(_ host: String) -> NSString { "host \(host)" as NSString }

    /// The icon the walk for `domain` ended at, or else its main domain's, whether or not its own mail was opened
    /// (decision 0131). Read from disk off the main thread. Nil when the phone holds neither, and for a shared mailbox's
    /// domain, whatever the company above it has.
    func icon(for domain: String) async -> CGImage? {
        if let image = iconInMemory(for: domain) { return image }
        guard sharedMailboxes?.contains(domain) == false else { return nil }
        let generation = cache.generation
        for find in [iconHost(for:), mainDomainWithIcon(for:)] {
            guard let host = await find(domain), let image = await icon(at: host, generation: generation),
                  cache.generation == generation else { continue }
            shownHosts[domain] = host
            return image
        }
        return nil
    }

    nonisolated private func iconHost(for domain: String) async -> String? { try? store.iconHost(for: domain) }

    /// The main domain of `domain`, if it has given an icon.
    nonisolated private func mainDomainWithIcon(for domain: String) async -> String? {
        guard let main = fetcher.hosts(for: domain).first, (try? store.hasIcon(host: main)) == true else { return nil }
        return main
    }

    /// The icon `host` gave: one image, whichever domains show it.
    private func icon(at host: String, generation: Int) async -> CGImage? {
        while true {
            if let image = inMemory.object(forKey: Self.iconKey(host)) { return image }
            let start = replacements
            guard let image = await picture(in: Self.fileURL(host), generation: generation),
                  cache.generation == generation else { return nil }
            guard replacements == start else { continue }
            inMemory.setObject(image, forKey: Self.iconKey(host))
            return image
        }
    }

    /// Reads and decodes `file` once for all that ask for it meanwhile: the rows of one company appear together.
    private func picture(in file: URL, generation: Int) async -> CGImage? {
        // One begun before a sign-out isn't for a row that asks after it, nor the other way round.
        guard cache.generation == generation else { return nil }
        if let read = reads[file], read.generation == generation { return await read.picture.value }
        let read = Task { [cache] () -> CGImage? in
            guard let picture = await cache.image(at: file, generation: generation) else { return nil }
            return await Self.decode(picture.data)
        }
        reads[file] = (generation, read)
        let image = await read.value
        // It may be a later one by now, after a sign-out or a new icon.
        if reads[file]?.picture == read { reads[file] = nil }
        return image
    }

    /// Off the main thread, and whole, so that drawing it decodes nothing. A tile fills the picture (decision 0179): decided
    /// here, as a file is read, so also for the files kept from before.
    nonisolated private static func decode(_ data: Data) async -> CGImage? {
        CGImageSourceCreateWithData(data as CFData, nil).flatMap {
            CGImageSourceCreateImageAtIndex($0, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        }.map(TilePicture.filled)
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

    /// Stops every walk and every lookup for the inbox, under way or waiting, and their requests. None starts until
    /// `removeAll()` ends: the mail that would lead to one is stored until then, and stays if the erase fails.
    public func cancelRequests() {
        isStopped = true
        waiting = []
        inboxOwed = false
        inboxRead?.cancel()
        inboxRead = nil
        inboxWaiting = []
        for lookup in inboxLookups.values { lookup.cancel() }
        inboxLookups = [:]
        for walk in walks.values { walk.cancel() }
        for request in requests.values { request.cancel() }
        for request in pageRequests.values { request.cancel() }
        for request in logoRequests.values { request.cancel() }
        walks = [:]
        requests = [:]
        pageRequests = [:]
        logoRequests = [:]
    }

    /// The account's mail and icons are gone, so lookups may start again. A failed erase never gets here.
    private func allowRequests() {
        isStopped = false
        startWaiting()
        startInboxLookups()
    }

    /// With the store erased: removes every icon. A request that ends later keeps nothing.
    public func removeAll() async throws {
        cancelRequests()
        defer {
            // Any begun while the files went has the old generation, so it would never give its place back.
            cancelRequests()
            inMemory.removeAllObjects()
            shownHosts = [:]
            version += 1
            allowRequests()
        }
        try await cache.removeAllFiles()
    }
}

extension EnvironmentValues {
    /// Where avatars get companies' icons. Nil shows initials for everyone.
    @Entry public var domainIcons: DomainIcons?
}
