import CryptoKit
import Foundation
import PillarSync

/// Tells a company's main domain from a suffix that unrelated owners share, such as `co.uk` or `github.io` (decision
/// 0109). The app's rules are `PublicSuffixList.dat` beside this file: the Public Suffix List as publicsuffix.org serves
/// it, under the Mozilla Public License 2.0, with its licence notice, date and commit in its first lines. It is replaced
/// by hand, together with `digest`.
struct PublicSuffixList: Sendable {
    /// The SHA-256 of the file. A changed or cut-off copy could lack a suffix, and a request could then go to it, so the
    /// app reads no other copy than this one.
    private static let digest = "1e517643606d13f3eff2f0b10e76e2617a257784f0737cd1e75e11134b6b52c7"

    static var file: URL? { Bundle.module.url(forResource: "PublicSuffixList", withExtension: "dat") }

    /// The list the app ships, read the first time it is used, which takes a moment: use it off the main thread. Nil if
    /// the file is missing or damaged. No domain then has a main domain, so none is asked for an icon.
    static let bundled = file
        .flatMap { try? Data(contentsOf: $0) }.flatMap(PublicSuffixList.init(file:))

    /// The rules, in ASCII form: whole suffixes; the parents of `*.` rules, whose every child is a suffix; and the names
    /// of `!` rules, which a `*.` rule would cover but which aren't suffixes.
    private var suffixes = Set<String>(), wildcards = Set<String>(), exceptions = Set<String>()
    /// The rules in the list's private section, each as it is written there but in ASCII form. Their owners hand out names
    /// under them, often for nothing, as a free subdomain service does.
    private var privateRules = Set<String>()

    /// `file` as it was downloaded. Nil if it has changed since.
    init?(file: Data) {
        guard SHA256.hash(data: file).map({ String(format: "%02x", $0) }).joined() == Self.digest else { return nil }
        self.init(text: String(decoding: file, as: UTF8.self))
    }

    /// The rules in `text`, one a line up to its first space, with `//` comments. Nil if any isn't a rule.
    init?(text: String) {
        var isPrivate = false
        for line in text.utf8.split(separator: UInt8(ascii: "\n")) {
            if line.elementsEqual("// ===BEGIN PRIVATE DOMAINS===".utf8) { isPrivate = true }
            if line.elementsEqual("// ===END PRIVATE DOMAINS===".utf8) { isPrivate = false }
            var rule = String(decoding: line.prefix { $0 > UInt8(ascii: " ") }, as: UTF8.self)
            guard !rule.isEmpty, !rule.hasPrefix("//") else { continue }
            let kind: WritableKeyPath<Self, Set<String>>, mark: String
            if rule.hasPrefix("*.") {
                (kind, mark) = (\.wildcards, "*.")
                rule.removeFirst(2)
            } else if rule.hasPrefix("!") {
                (kind, mark) = (\.exceptions, "!")
                rule.removeFirst()
            } else {
                (kind, mark) = (\.suffixes, "")
            }
            guard let name = Self.ascii(rule) else { return nil }
            self[keyPath: kind].insert(name)
            if isPrivate { privateRules.insert(mark + name) }
        }
    }

    /// The part of `domain` its owner registered: the longest suffix that applies and one label more, in ASCII form. Nil
    /// for a suffix itself, and for anything that isn't a host name.
    func mainDomain(of domain: String) -> String? { registered(domain)?.mainDomain }

    /// Whether the suffix above the main domain of `domain` is from the list's private section, so that its main domain is a
    /// name a service handed out rather than a registered domain. False when it has no main domain.
    func isUnderPrivateSuffix(_ domain: String) -> Bool { registered(domain)?.isPrivate ?? false }

    private func registered(_ domain: String) -> (mainDomain: String, isPrivate: Bool)? {
        guard let domain = Self.ascii(domain) else { return nil }
        let labels = domain.split(separator: ".")
        // The domain, then each of its parents.
        let names = labels.indices.map { labels[$0...].joined(separator: ".") }
        if let exception = names.first(where: exceptions.contains) {
            return (exception, privateRules.contains("!" + exception))
        }
        for index in names.indices {
            let rule: String
            if suffixes.contains(names[index]) {
                rule = names[index]
            } else if index + 1 < names.count, wildcards.contains(names[index + 1]) {
                rule = "*." + names[index + 1]
            } else {
                continue
            }
            return index > 0 ? (names[index - 1], privateRules.contains(rule)) : nil
        }
        // A top-level domain that isn't listed is a suffix too, by the list's own algorithm.
        return names.count > 1 ? (names[names.count - 2], false) : nil
    }

    /// Top-level domains on the list that no public website is under: `home.arpa` is for home networks, and `onion` for
    /// Tor.
    private static let notPublic: Set = ["arpa", "onion"]

    /// Whether the last part of `host`, in ASCII form, is a top-level domain on the list, which has every public one, and
    /// one that websites are under. A name a home network made up, or one under `local`, isn't.
    func isInPublicDNS(_ host: String) -> Bool {
        guard let top = host.split(separator: ".").last.map(String.init), !Self.notPublic.contains(top) else { return false }
        return suffixes.contains(top) || wildcards.contains(top)
    }

    /// The most bytes of a host name in DNS.
    private static let nameLimit = 253

    /// `name` in lower case, with each label in another script in its ASCII form, such as `xn--p1ai`. Nil if it isn't a
    /// host name, or is too long to be one. The length comes first, since a site can name a host of any length, and
    /// `registered(_:)` takes time by the square of its labels.
    static func ascii(_ name: String) -> String? {
        guard name.utf8.count <= nameLimit else { return nil }
        var ascii = name.lowercased()
        if !ascii.utf8.allSatisfy({ $0 < 0x80 }) {
            var url = URLComponents()
            url.host = ascii
            ascii = url.encodedHost ?? ""
        }
        return TrackerHosts.isPlainHost(ascii) ? ascii : nil
    }
}
