import Foundation
import PillarSync

/// The domains where anyone can have an address, from `SharedMailboxDomains.txt` beside this file, so mail from one
/// says nothing about a company (decision 0099). The file is read as `TrackerHosts.txt` is, and a domain on it covers
/// its subdomains too, since some of these services give each user one.
public struct SharedMailboxDomains: Sendable {
    private let list: TrackerHosts

    init(text: String) { list = TrackerHosts(text: text) }

    static var file: URL? { Bundle.module.url(forResource: "SharedMailboxDomains", withExtension: "txt") }

    /// The list the app ships. Nil if the file is missing: no domain can then be called a company's.
    public static let bundled = file
        .flatMap { try? String(contentsOf: $0, encoding: .utf8) }
        .map(SharedMailboxDomains.init(text:))

    /// Whether `domain` is a listed domain or a subdomain of one, in any case, with or without a trailing dot.
    public func contains(_ domain: String) -> Bool { list.contains(host: domain) }
}
