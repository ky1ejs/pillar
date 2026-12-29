import Dispatch
import Foundation
import GRDB
import PillarStore
import PillarSync
import Synchronization
import Testing
import dnssd
@testable import PillarAvatars

// The lookup of a company's logo record in DNS (decision 0155). No test here asks real DNS: they give the records
// themselves, or stand in for the three calls of the system's API.

/// Reading a record's data.
struct CompanyLogoRecordTests {
    private static let url = "https://files.example.com/logo.svg"

    /// The data of a TXT record of these strings, each after its length.
    fileprivate static func data(_ strings: String...) -> [UInt8] {
        strings.flatMap { [UInt8($0.utf8.count)] + Array($0.utf8) }
    }

    /// The first seven are the forms real companies' records take.
    @Test(arguments: [
        ("v=BIMI1; l=\(url); a=https://example.com/a.pem", url),
        ("v=BIMI1;l=\(url);a=https://example.com/a.pem", url),
        ("v=BIMI1; l=\(url); a=https://example.com/a.pem;", url),
        ("v=BIMI1; l=\(url);", url),
        ("v=BIMI1; l=\(url)", url),
        ("v=BIMI1; l=\(url); a=;", url),
        ("v=BIMI1;l=\(url);a=", url),
        ("v = BIMI1 ;\tl = \(url) ; a = ", url),
        ("v=BIMI1; a=https://example.com/a.pem; avp=brand; l=\(url)", url),
        ("v=BIMI1; l=\(url)?a=b&c==", url + "?a=b&c=="),
        // No logo.
        ("v=BIMI1; l=; a=;", nil), ("v=BIMI1; l=", nil), ("v=BIMI1; l", nil), ("v=BIMI1", nil), ("v=BIMI1;", nil),
        ("v=BIMI1; a=\(url)", nil), ("v=BIMI1; L=\(url)", nil), ("v=BIMI1; ll=\(url)", nil),
        ("v=BIMI1; l=\(url); l=\(url)", nil), ("v=BIMI1; l=\(url) \(url)", nil), ("v=BIMI1; l=https://exämple.com/a.svg", nil),
        ("v=BIMI1; l=https://files.example.com/\u{0}a.svg", nil),
        // Not such a record.
        ("", nil), ("l=\(url)", nil), ("l=\(url); v=BIMI1", nil), ("; v=BIMI1; l=\(url)", nil), ("v=BIMI2; l=\(url)", nil),
        ("v=BIMI11; l=\(url)", nil), ("v=bimi1; l=\(url)", nil), ("V=BIMI1; l=\(url)", nil), ("v=BIMI1 l=\(url)", nil),
        ("v=spf1 -all", nil), ("v=BIMI1\u{301}; l=\(url)", nil),
    ] as [(String, String?)])
    func aRecordNamesItsLogo(text: String, url: String?) {
        #expect(CompanyLogoRecord.logoURL(in: [Self.data(text)])?.absoluteString == url)
    }

    @Test func theStringsOfARecordAreJoined() {
        let long = Self.url + "?" + String(repeating: "a", count: 200)
        #expect(CompanyLogoRecord.logoURL(in: [Self.data("v=BI", "", "MI1; l=" + long.prefix(100), String(long.dropFirst(100)))])?
            .absoluteString == long)
    }

    @Test func onlyOneRecordMayCount() {
        let logo = Self.data("v=BIMI1; l=\(Self.url)"), other = Self.data("v=spf1 -all"), declined = Self.data("v=BIMI1; l=;")
        #expect(CompanyLogoRecord.logoURL(in: []) == nil)
        #expect(CompanyLogoRecord.logoURL(in: [other, logo, other])?.absoluteString == Self.url)
        #expect(CompanyLogoRecord.logoURL(in: [logo, declined]) == nil)
        #expect(CompanyLogoRecord.logoURL(in: [declined, logo]) == nil)
    }

    @Test func aRecordOver4KibibytesIsNone() {
        func record(bytes: Int) -> [UInt8] {
            // Strings of 255 bytes, and a last one with what is left, a length byte before each.
            var text = Array("v=BIMI1; l=\(Self.url); b=".utf8), data: [UInt8] = []
            while data.count < bytes {
                let length = min(255, bytes - data.count - 1)
                text += Array(repeating: UInt8(ascii: "b"), count: max(0, length - text.count))
                data += [UInt8(length)] + text.prefix(length)
                text.removeFirst(length)
            }
            return data
        }
        #expect(record(bytes: 4_096).count == 4_096 && record(bytes: 4_097).count == 4_097)
        #expect(CompanyLogoRecord.logoURL(in: [record(bytes: 4_096)]) != nil)
        #expect(CompanyLogoRecord.logoURL(in: [record(bytes: 4_097)]) == nil)
    }

    @Test func dataThatIsNotSoundIsNone() {
        let sound = Self.data("v=BIMI1; l=\(Self.url);")
        #expect(CompanyLogoRecord.logoURL(in: [sound]) != nil)
        let unsound: [[UInt8]] = [
            [], [0], [1], [255], [255] + sound.dropFirst(), [sound[0] + 1] + sound.dropFirst(), sound.dropLast(),
            sound + [1], sound + [5, 0x61], sound + [1, 0xFF], sound + [2, 0xC0, 0x80], sound + [3, 0xED, 0xA0, 0x80],
            // A character cut off at the end.
            sound + [1, 0xC3],
        ]
        for data in unsound { #expect(CompanyLogoRecord.logoURL(in: [data]) == nil, "\(data)") }
        #expect(CompanyLogoRecord.logoURL(in: [sound + [1, 0xC3, 1, 0xA9]]) != nil, "A character across two strings")
    }

    /// Whoever runs the domain picks the bytes. In the test's unoptimised build too, the worst take a moment.
    @Test func noRecordTakesLongToRead() {
        let marks = Array("v=BIMI1; l=a".utf8) + Array(repeating: [0xCC, 0x81], count: 2_000).joined()
        func data(_ text: [UInt8]) -> [UInt8] {
            stride(from: 0, to: text.count, by: 255).flatMap { start -> [UInt8] in
                let string = text[start..<min(start + 255, text.count)]
                return [UInt8(string.count)] + string
            }
        }
        let records = [marks, Array(repeating: UInt8(ascii: ";"), count: 4_000), Array("v=BIMI1".utf8) + Array(repeating: UInt8(ascii: ";"), count: 4_000),
                       Array(repeating: UInt8(ascii: " "), count: 4_000)].map(data)
        #expect(records.allSatisfy { $0.count <= 4_096 })
        let start = Duration.onThisThread
        for record in records { #expect(CompanyLogoRecord.logoURL(in: Array(repeating: record, count: 64)) == nil) }
        let time = .onThisThread - start
        #expect(time < .seconds(10), "\(time)")
    }
}

/// Which name is asked for, whatever mail was opened.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(10)))
struct CompanyLogoNameTests {
    /// The names asked of DNS, each answered by `answer`.
    private final class Names: Sendable {
        private let recorded = Mutex<[String]>([])
        private let answer: @Sendable () async throws -> [[UInt8]]
        var asked: [String] { recorded.withLock { $0 } }
        init(answer: @escaping @Sendable () async throws -> [[UInt8]] = { [] }) { self.answer = answer }

        func ask(_ name: String) async throws -> [[UInt8]] {
            recorded.withLock { $0.append(name) }
            return try await answer()
        }
    }

    /// `example` is a top-level domain here, as it isn't on the app's list.
    private nonisolated static let suffixes = PublicSuffixList(text: "com\nexample\nco.example\narpa\nonion\n")

    @MainActor
    private struct Fixture {
        let store: MailStore
        let icons: DomainIcons
        let sites = RecordingSites { _ in .missing }
        let folder = FileManager.default.temporaryDirectory.appending(path: "LogoNames-\(UUID().uuidString)")
        private let shared = SharedMailboxDomains(text: "mailbox.example\nrelay.shop.example")

        init(_ names: Names, suffixes: PublicSuffixList? = suffixes, isOnline: @escaping @Sendable () async -> Bool = { true }) throws {
            store = try .inMemory()
            icons = DomainIcons(
                store: store, fetcher: DomainIconFetcher(transport: sites, trackers: TrackerHosts([]), suffixes: { suffixes }),
                logoRecords: CompanyLogoDNS(suffixes: { suffixes }, records: names.ask), folder: folder,
                sharedMailboxes: shared, isOnline: isOnline)
        }

        /// Opens verified mail from each of `domains`, as a thread on screen does.
        func open(_ domains: [String]) throws {
            try store.apply(SyncBatch(messages: domains.map { domain in
                Message(
                    id: domain, threadID: "t", internalDate: .now, labelIDs: [Label.inboxID], snippet: "",
                    headers: MessageHeaders(subject: "Sale", from: EmailAddress(address: "news@\(domain)")), dmarcVerdict: .pass)
            }))
            icons.opened(try store.recordOpenedDomains(messageIDs: domains, at: .now, isShared: shared.contains))
        }

        func settle() async throws {
            try await wait("the walks to end") {
                (Mirror(reflecting: icons).descendant("walks") as? [String: Task<Void, Never>])?.isEmpty == true
            }
        }

        /// Each main domain asked for its logo: whether it has one, or nil when that isn't known.
        var kept: [String: Bool?] {
            get throws {
                try store.reader.read { db in
                    Dictionary(uniqueKeysWithValues: try Row.fetchAll(db, sql: "SELECT domain, hasLogo FROM companyLogo")
                        .map { ($0["domain"] as String, $0["hasLogo"] as Bool?) })
                }
            }
        }
    }

    @Test(arguments: [
        ("k7f3.mail.shop.example", ["default._bimi.shop.example."]), ("shop.example", ["default._bimi.shop.example."]),
        ("MAIL.Shop.Example", ["default._bimi.shop.example."]), ("a.b.c.d.e.f.shop.co.example", ["default._bimi.shop.co.example."]),
        ("default._bimi.shop.example", []), ("other._bimi.shop.example", []),
        // Suffixes many owners share.
        ("example", []), ("co.example", []), ("com", []),
        // No plain public host names.
        ("192.0.2.1", []), ("[192.0.2.1]", []), ("localhost", []), ("shop.example:53", []), ("shop..example", []), ("shöp.example", []),
        ("shop example", []), ("printer.local", []), ("a.printer.local", []), ("nas.mynet", []), ("nas.home.arpa", []),
        ("shop.onion", []),
        // At or below a shared mailbox domain.
        ("mailbox.example", []), ("ada.mailbox.example", []), ("relay.shop.example", []), ("a.relay.shop.example", []),
    ])
    func onlyTheMainDomainIsLookedUp(domain: String, asked: [String]) async throws {
        let names = Names(), fixture = try Fixture(names)
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        try fixture.open([domain])
        try await fixture.settle()
        #expect(names.asked == asked)
    }

    /// Many senders below one company, one for each recipient: one name, once.
    @Test func aSubdomainForEachRecipientAsksOneNameOnce() async throws {
        let names = Names(), fixture = try Fixture(names)
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        try fixture.open((0..<20).map { "r\($0).mail.shop.example" })
        try await fixture.settle()
        #expect(names.asked == ["default._bimi.shop.example."])
        #expect(try fixture.kept == ["shop.example": false])
    }

    @Test func withNoPublicSuffixListNothingIsAsked() async throws {
        let names = Names(), fixture = try Fixture(names, suffixes: nil)
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        try fixture.open(["shop.example", "news.shop.example"])
        try await fixture.settle()
        #expect(names.asked.isEmpty)
    }

    /// Whatever a caller hands the source itself.
    @Test(arguments: ["news.shop.example", "example", "com", "printer.local", "shop.test", "nas.arpa", "shop.example.", "", "SHOP.example"])
    func theSourceRefusesAnythingButAMainDomain(domain: String) async {
        let names = Names()
        await #expect(throws: DomainIconFetcher.NoAnswer.failed) {
            try await CompanyLogoDNS(suffixes: { Self.suffixes }, records: names.ask).logoURL(for: domain)
        }
        await #expect(throws: DomainIconFetcher.NoAnswer.failed) {
            try await CompanyLogoDNS(suffixes: { nil }, records: names.ask).logoURL(for: "shop.example")
        }
        #expect(names.asked.isEmpty)
    }

    // MARK: Answers

    /// No record is an answer. A failure isn't, and nor is "no record" once the connection has gone, which is what the
    /// system says without one.
    @Test func aFailureOrALostConnectionKeepsNothing() async throws {
        for (fails, stillOnline, kept) in [(false, true, false), (true, true, nil), (false, false, nil)] as [(Bool, Bool, Bool?)] {
            let online = Atomic(true)
            let names = Names {
                online.store(stillOnline, ordering: .relaxed)
                if fails { throw DomainIconFetcher.NoAnswer.failed }
                return []
            }
            let fixture = try Fixture(names, isOnline: { online.load(ordering: .relaxed) })
            defer { try? FileManager.default.removeItem(at: fixture.folder) }
            try fixture.open(["shop.example"])
            try await fixture.settle()
            #expect(try fixture.kept == ["shop.example": kept])
            #expect(fixture.sites.urls.isEmpty == !stillOnline, "The icon")
        }
    }

    @Test func offlineNothingIsAskedOrNoted() async throws {
        let names = Names(), fixture = try Fixture(names, isOnline: { false })
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        try fixture.open(["shop.example"])
        try await fixture.settle()
        #expect(try names.asked.isEmpty && fixture.kept.isEmpty)
    }

    // MARK: Limit and sign-out

    /// Eight companies in one thread: three lookups at once, off the main thread, and sign-out cancels those and drops the rest.
    @Test func atMostThreeLookUpAtOnceAndSignOutCancelsThem() async throws {
        let system = FakeDNSService()
        let names = Names {
            dispatchPrecondition(condition: .notOnQueue(.main))
            return try await TXTQuery(name: "default._bimi.shop.example.", timeLimit: .seconds(600), calls: system.calls).records()
        }
        let fixture = try Fixture(names)
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        try fixture.open((0..<8).map { "news.shop\($0).example" })
        try await wait("three lookups") { system.live == 3 }
        try await Task.sleep(for: .milliseconds(200))
        #expect(system.live == 3 && names.asked.count == 3)

        let walks = try fixture.icons.lookupsUnderWay()
        try fixture.store.eraseAll()
        try await fixture.icons.removeAll()
        try await wait("the lookups to be cancelled") { system.live == 0 }
        try await waitForEnd(of: walks)
        try await fixture.settle()
        try await Task.sleep(for: .milliseconds(200))
        #expect(system.freed == 3 && names.asked.count == 3)
        #expect(try fixture.kept.isEmpty && fixture.sites.urls.isEmpty)
    }
}

/// One lookup, on made-up answers of the system's API.
@Suite(.timeLimit(.minutes(10)))
struct TXTQueryTests {
    private static let one = CompanyLogoRecordTests.data("one"), two = CompanyLogoRecordTests.data("two")
    private static let add = kDNSServiceFlagsAdd, more = kDNSServiceFlagsAdd | kDNSServiceFlagsMoreComing

    private func records(_ system: FakeDNSService, timeLimit: Duration = .seconds(50)) async throws -> [[UInt8]] {
        try await TXTQuery(name: "default._bimi.shop.example.", timeLimit: timeLimit, calls: system.calls).records()
    }

    @Test func theRecordsOfOneAnswerAreGathered() async throws {
        let alias = FakeDNSService.Reply(type: kDNSServiceType_CNAME, data: Self.one)
        for (replies, expected) in [
            ([.init(data: Self.one)], [Self.one]),
            ([.init(flags: Self.more, data: Self.one), .init(data: Self.two)], [Self.one, Self.two]),
            // Twice the same, as over two networks.
            ([.init(flags: Self.more, data: Self.one), .init(data: Self.one)], [Self.one]),
            ([.init(flags: Self.more, data: Self.one), .init(flags: kDNSServiceFlagsMoreComing, data: Self.one), .init(data: Self.two)],
             [Self.two]),
            ([alias, .init(data: Self.two)], [Self.two]),
            ([alias, .init(error: kDNSServiceErr_NoSuchRecord)], []),
            ([.init(data: Array(repeating: 1, count: 60_000))], [Array(repeating: 1, count: 4_097)]),
            ((0..<200).map { .init(flags: Self.more, data: CompanyLogoRecordTests.data("\($0)")) }, [[]]),
        ] as [([FakeDNSService.Reply], [[UInt8]])] {
            let system = FakeDNSService(replies)
            #expect(try await records(system) == expected)
            #expect(system.names == ["default._bimi.shop.example."])
            #expect(system.freed == 1 && system.live == 0)
        }
    }

    @Test(arguments: [kDNSServiceErr_NoSuchRecord, kDNSServiceErr_NoSuchName])
    func noSuchRecordOrNameIsNone(error: Int) async throws {
        let system = FakeDNSService([.init(error: error)])
        #expect(try await records(system) == [])
        #expect(system.freed == 1)
    }

    /// Every other error of the API can't tell.
    @Test func anyOtherErrorIsNoAnswer() async throws {
        let none = [kDNSServiceErr_NoSuchRecord, kDNSServiceErr_NoSuchName]
        for error in Array(-65_573 ... -65_537) + [-1, 1] where !none.contains(error) {
            let system = FakeDNSService([.init(error: error)])
            await #expect(throws: DomainIconFetcher.NoAnswer.failed, "\(error)") { try await records(system) }
            #expect(system.freed == 1)
        }
    }

    /// The call itself fails, which leaves no reference to free, or the queue can't be set, which leaves one.
    @Test func aLookupThatCannotStartIsNoAnswer() async throws {
        let refused = FakeDNSService(queryError: kDNSServiceErr_BadParam)
        await #expect(throws: DomainIconFetcher.NoAnswer.failed) { try await records(refused) }
        #expect(refused.freed == 0 && refused.names.count == 1)
        let noQueue = FakeDNSService(queueError: kDNSServiceErr_NoMemory)
        await #expect(throws: DomainIconFetcher.NoAnswer.failed) { try await records(noQueue) }
        #expect(noQueue.freed == 1 && noQueue.live == 0)
    }

    // MARK: The reference

    /// `FakeDNSService` stops the test process if a reference is freed twice, or off its queue.
    @Test func aTimeoutFreesTheReferenceOnce() async throws {
        #expect(TXTQuery.timeLimit == .seconds(5))
        let system = FakeDNSService()
        let start = ContinuousClock.now
        await #expect(throws: DomainIconFetcher.NoAnswer.failed) { try await records(system, timeLimit: .milliseconds(200)) }
        #expect(ContinuousClock.now - start >= .milliseconds(200))
        #expect(system.freed == 1 && system.live == 0)
    }

    /// An answer, then the time limit and a cancellation: neither does anything.
    @Test func whatComesAfterTheAnswerDoesNothing() async throws {
        let system = FakeDNSService([.init(data: Self.one), .init(data: Self.two), .init(error: kDNSServiceErr_Timeout)])
        let query = TXTQuery(name: "a.example.", timeLimit: .milliseconds(100), calls: system.calls)
        let lookup = Task {
            let records = try await query.records()
            try? await Task.sleep(for: .milliseconds(300))
            return records
        }
        while system.freed == 0 { try await Task.sleep(for: .milliseconds(1)) }
        try await Task.sleep(for: .milliseconds(150))
        lookup.cancel()
        #expect(try await lookup.value == [Self.one])
        #expect(system.freed == 1)
        #expect(system.delivered == 1, "The system called after its reference was freed")
    }

    @Test func aCancelledLookupFreesTheReferenceOnceAndDropsItsAnswer() async throws {
        let system = FakeDNSService()
        let lookup = Task { try await records(system) }
        while system.live == 0 { try await Task.sleep(for: .milliseconds(1)) }
        lookup.cancel()
        await #expect(throws: CancellationError.self) { try await lookup.value }
        #expect(system.freed == 1 && system.live == 0)
        system.reply([.init(data: Self.one)])
        #expect(system.delivered == 0)
    }

    @Test func aLookupCancelledBeforeItStartsAsksNothing() async throws {
        let system = FakeDNSService()
        let lookup = Task {
            while !Task.isCancelled { await Task.yield() }
            return try await records(system)
        }
        lookup.cancel()
        await #expect(throws: CancellationError.self) { try await lookup.value }
        #expect(system.names.isEmpty)
    }

    /// Cancellations, answers and time limits that come at about the same time, in every order.
    @Test func anAnswerACancellationAndATimeoutAtOnceFreeTheReferenceOnce() async throws {
        for round in 0..<300 {
            let system = FakeDNSService([.init(flags: Self.more, data: Self.one), .init(data: Self.two)])
            let lookup = Task { try await records(system, timeLimit: .microseconds(round % 3 * 50)) }
            if round % 2 == 0 { try await Task.sleep(for: .microseconds(round % 7 * 20)) }
            lookup.cancel()
            _ = await lookup.result
            #expect(system.live == 0 && system.freed == system.names.count)
        }
    }
}

/// Stands in for the system's API as its header describes it: it calls back on the queue it was given, one reply a call,
/// until the reference is freed, which it checks happens once and on that queue.
private final class FakeDNSService: Sendable {
    struct Reply {
        var flags = kDNSServiceFlagsAdd
        var error = kDNSServiceErr_NoError
        var type = kDNSServiceType_TXT
        var data: [UInt8] = []
    }

    /// Unchecked: the pointers are only handed back, on the queue they belong to.
    private struct Query: @unchecked Sendable {
        let service: DNSServiceRef
        let reply: DNSServiceQueryRecordReply
        let context: UnsafeMutableRawPointer
        var queue: DispatchQueue?
    }

    private struct State {
        var queries: [Query] = []
        var names: [String] = []
        var freed = 0
        var delivered = 0
    }

    private let state = Mutex(State())
    private let replies: [Reply]
    private let queryError: Int
    private let queueError: Int

    var names: [String] { state.withLock { $0.names } }
    /// How many references are in use.
    var live: Int { state.withLock { $0.queries.count } }
    var freed: Int { state.withLock { $0.freed } }
    var delivered: Int { state.withLock { $0.delivered } }

    /// Answers each query with `replies`, once it has a queue.
    init(_ replies: [Reply] = [], queryError: Int = kDNSServiceErr_NoError, queueError: Int = kDNSServiceErr_NoError) {
        self.replies = replies
        self.queryError = queryError
        self.queueError = queueError
    }

    var calls: DNSServiceCalls {
        DNSServiceCalls(
            query: { [self] service, flags, name, reply, context in
                precondition(flags == DNSServiceFlags(kDNSServiceFlagsReturnIntermediates))
                state.withLock { $0.names.append(name) }
                guard queryError == kDNSServiceErr_NoError else { return DNSServiceErrorType(queryError) }
                let new = OpaquePointer(UnsafeMutablePointer<UInt8>.allocate(capacity: 1))
                service = new
                let query = Query(service: new, reply: reply, context: context)
                state.withLock { $0.queries.append(query) }
                return DNSServiceErrorType(kDNSServiceErr_NoError)
            },
            setQueue: { [self] service, queue in
                guard queueError == kDNSServiceErr_NoError else { return DNSServiceErrorType(queueError) }
                let address = Int(bitPattern: service)
                state.withLock { state in
                    for index in state.queries.indices where Int(bitPattern: state.queries[index].service) == address {
                        state.queries[index].queue = queue
                    }
                }
                reply(replies)
                return DNSServiceErrorType(kDNSServiceErr_NoError)
            },
            deallocate: { [self] service in
                let address = Int(bitPattern: service)
                let query = state.withLock { state -> Query? in
                    state.freed += 1
                    return state.queries.firstIndex { Int(bitPattern: $0.service) == address }.map { state.queries.remove(at: $0) }
                }
                guard let query else { preconditionFailure("Freed twice") }
                if let queue = query.queue { dispatchPrecondition(condition: .onQueue(queue)) }
                UnsafeMutablePointer<UInt8>(service).deallocate()
            })
    }

    /// Calls back with each of `replies`, for every reference still in use then.
    func reply(_ replies: [Reply]) {
        for query in state.withLock({ $0.queries }) {
            query.queue?.async { [self] in
                for reply in replies {
                    let isLive = state.withLock { state in
                        let isLive = state.queries.contains { $0.service == query.service }
                        if isLive { state.delivered += 1 }
                        return isLive
                    }
                    guard isLive else { return }
                    reply.data.withUnsafeBytes { data in
                        query.reply(
                            query.service, DNSServiceFlags(reply.flags), 0, DNSServiceErrorType(reply.error), "a.example.",
                            UInt16(reply.type), UInt16(kDNSServiceClass_IN), UInt16(data.count), data.baseAddress, 60, query.context)
                    }
                }
            }
        }
    }
}
