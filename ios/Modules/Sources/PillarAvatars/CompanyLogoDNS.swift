import Dispatch
import Foundation
import dnssd

/// Finds a company's published logo in DNS (decision 0155): the TXT record at `default._bimi.` and the company's main
/// domain, asked of the system's own resolver. Nothing else is ever looked up.
public struct CompanyLogoDNS: CompanyLogoRecords {
    public static let live = CompanyLogoDNS { try await TXTQuery(name: $0).records() }

    /// Gives the list that tells a main domain. With no list, nothing is asked.
    private let suffixes: @Sendable () -> PublicSuffixList?
    /// The data of each TXT record at a name, none if there is no such record. Throws when that can't be told.
    private let records: @Sendable (_ name: String) async throws -> [[UInt8]]

    init(suffixes: @escaping @Sendable () -> PublicSuffixList? = { .bundled },
         records: @escaping @Sendable (_ name: String) async throws -> [[UInt8]]) {
        self.suffixes = suffixes
        self.records = records
    }

    /// Asks nothing and throws if `mainDomain` isn't a main domain in public DNS. So a subdomain is never asked for, even
    /// by mistake, and nor is a name ending in `.local`, which the system would ask the local network for.
    public func logoURL(for mainDomain: String) async throws -> URL? {
        guard let suffixes = suffixes(), suffixes.mainDomain(of: mainDomain) == mainDomain,
              suffixes.isInPublicDNS(mainDomain) else { throw DomainIconFetcher.NoAnswer.failed }
        // The dot at the end keeps the system from trying the network's search domains.
        let found = try await records("default._bimi.\(mainDomain).")
        guard !found.isEmpty else { throw DomainIconFetcher.NoAnswer.notFound }
        return CompanyLogoRecord.logoURL(in: found)
    }
}

/// Reads the data of TXT records, which whoever runs the domain wrote. It compares bytes, since comparing `String`s made
/// for the purpose can take seconds (decision 0135).
enum CompanyLogoRecord {
    /// The most bytes in one record's data.
    static let byteLimit = 4096

    /// The logo's URL in the one record that counts. Nil if none counts or more than one does, or it names no URL.
    static func logoURL(in records: [[UInt8]]) -> URL? {
        let counted = records.compactMap(tags)
        guard counted.count == 1 else { return nil }
        let locations = counted[0].filter { $0.name.elementsEqual("l".utf8) }
        // Visible ASCII, as every URL is.
        guard locations.count == 1, let value = locations.first?.value, !value.isEmpty,
              value.allSatisfy({ (0x21...0x7E).contains($0) }) else { return nil }
        return URL(string: String(decoding: value, as: UTF8.self), encodingInvalidCharacters: false)
    }

    private typealias Tag = (name: ArraySlice<UInt8>, value: ArraySlice<UInt8>)

    /// The tags of the record in `data`, or nil if it doesn't count: its first tag isn't `v=BIMI1`, it is too long, or
    /// it isn't sound.
    private static func tags(of data: [UInt8]) -> [Tag]? {
        guard data.count <= byteLimit, let text = text(of: data) else { return nil }
        let tags = text.split(separator: UInt8(ascii: ";"), omittingEmptySubsequences: false).map { part -> Tag in
            let equals = part.firstIndex(of: UInt8(ascii: "=")) ?? part.endIndex
            return (trimmed(part[..<equals]), trimmed(part[equals...].dropFirst()))
        }
        guard let version = tags.first, version.name.elementsEqual("v".utf8), version.value.elementsEqual("BIMI1".utf8)
        else { return nil }
        return tags
    }

    /// The record's strings joined, each a length in one byte and then its bytes. Nil if one runs past the end, or the
    /// whole isn't UTF-8.
    private static func text(of data: [UInt8]) -> [UInt8]? {
        var text: [UInt8] = [], rest = data[...]
        while let length = rest.popFirst() {
            guard rest.count >= Int(length) else { return nil }
            text += rest.prefix(Int(length))
            rest = rest.dropFirst(Int(length))
        }
        return String(validating: text, as: UTF8.self) == nil ? nil : text
    }

    private static func trimmed(_ part: ArraySlice<UInt8>) -> ArraySlice<UInt8> {
        func isSpace(_ byte: UInt8) -> Bool { byte == UInt8(ascii: " ") || byte == UInt8(ascii: "\t") }
        guard let last = part.lastIndex(where: { !isSpace($0) }) else { return [] }
        return part[...last].drop(while: isSpace)
    }
}

/// The three calls of the system's DNS-SD API a lookup makes. Tests stand in for them, so that none asks real DNS.
struct DNSServiceCalls: Sendable {
    var query: @Sendable (
        _ service: inout DNSServiceRef?, _ flags: DNSServiceFlags, _ name: String,
        _ reply: @escaping DNSServiceQueryRecordReply, _ context: UnsafeMutableRawPointer
    ) -> DNSServiceErrorType = { service, flags, name, reply, context in
        DNSServiceQueryRecord(
            &service, flags, 0, name, UInt16(kDNSServiceType_TXT), UInt16(kDNSServiceClass_IN), reply, context)
    }
    var setQueue: @Sendable (DNSServiceRef, DispatchQueue) -> DNSServiceErrorType = { DNSServiceSetDispatchQueue($0, $1) }
    var deallocate: @Sendable (DNSServiceRef) -> Void = { DNSServiceRefDeallocate($0) }
}

/// One lookup of the TXT records at a name. The system calls back on the queue the lookup runs on, so nothing here runs at
/// the same time as anything else. However the lookup ends, `finish` frees the system's reference, once and on that
/// queue, after which the system makes no call.
actor TXTQuery {
    static let timeLimit: Duration = .seconds(5)
    /// More records than this at one name are read as one that names no logo: no company's logo has them.
    static let recordLimit = 64

    private let queue = DispatchSerialQueue(label: "dev.kylejs.pillar.logo-records", qos: .utility)
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private let name: String
    private let timeLimit: Duration
    private let calls: DNSServiceCalls
    private var service: DNSServiceRef?
    private var waiting: CheckedContinuation<[[UInt8]], any Error>?
    private var found: [[UInt8]] = []

    init(name: String, timeLimit: Duration = timeLimit, calls: DNSServiceCalls = DNSServiceCalls()) {
        self.name = name
        self.timeLimit = timeLimit
        self.calls = calls
    }

    /// The data of each record, cut off just past `CompanyLogoRecord.byteLimit`. None if DNS says there is no such record
    /// or name. Throws `NoAnswer.failed` on any other error and after the time limit. Call it once.
    func records() async throws -> [[UInt8]] {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                waiting = continuation
                start()
            }
        } onCancel: {
            queue.async { self.assumeIsolated { $0.finish(.failure(CancellationError())) } }
        }
    }

    private func start() {
        // `self` outlives the reference: `records()` holds it until `finish`, which frees the reference first.
        let context = Unmanaged.passUnretained(self).toOpaque()
        // Without this flag, the system says nothing when there is no record.
        let flags = DNSServiceFlags(kDNSServiceFlagsReturnIntermediates)
        let error = calls.query(&service, flags, name, { _, flags, _, error, _, type, _, length, data, _, context in
            guard let context else { return }
            // Of a record's data, only what is read below is copied.
            let isRecord = error == kDNSServiceErr_NoError && type == UInt16(kDNSServiceType_TXT)
            let bytes = isRecord ? data.map {
                [UInt8](UnsafeRawBufferPointer(start: $0, count: min(Int(length), CompanyLogoRecord.byteLimit + 1)))
            } ?? [] : nil
            Unmanaged<TXTQuery>.fromOpaque(context).takeUnretainedValue().assumeIsolated {
                $0.received(bytes, flags: flags, error: error)
            }
        }, context)
        guard error == kDNSServiceErr_NoError, let service, calls.setQueue(service, queue) == kDNSServiceErr_NoError
        else { return finish(.failure(DomainIconFetcher.NoAnswer.failed)) }
        let (seconds, attoseconds) = timeLimit.components
        queue.asyncAfter(deadline: .now() + Double(seconds) + Double(attoseconds) / 1e18) { [weak self] in
            self?.assumeIsolated { $0.finish(.failure(DomainIconFetcher.NoAnswer.failed)) }
        }
    }

    /// `record` is nil for a step on the way, such as an alias to another name, which the system follows itself.
    private func received(_ record: [UInt8]?, flags: DNSServiceFlags, error: DNSServiceErrorType) {
        switch Int(error) {
        case kDNSServiceErr_NoError: break
        case kDNSServiceErr_NoSuchRecord, kDNSServiceErr_NoSuchName: return finish(.success([]))
        default: return finish(.failure(DomainIconFetcher.NoAnswer.failed))
        }
        if let record {
            if flags & DNSServiceFlags(kDNSServiceFlagsAdd) == 0 {
                // It went while the lookup was under way.
                found.removeAll { $0 == record }
            } else if !found.contains(record) {
                // The same record can come again, such as over a second network.
                found.append(record)
            }
        }
        if found.count > Self.recordLimit { return finish(.success([[]])) }
        // The records of one answer come one call each, all but the last with this flag.
        if !found.isEmpty, flags & DNSServiceFlags(kDNSServiceFlagsMoreComing) == 0 { finish(.success(found)) }
    }

    /// Ends the lookup. Does nothing once it has ended.
    private func finish(_ result: Result<[[UInt8]], any Error>) {
        if let service { calls.deallocate(service) }
        service = nil
        waiting?.resume(with: result)
        waiting = nil
    }
}
