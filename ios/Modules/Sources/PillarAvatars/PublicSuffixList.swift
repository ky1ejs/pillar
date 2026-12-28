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

    /// `file` as it was downloaded. Nil if it has changed since.
    init?(file: Data) {
        guard SHA256.hash(data: file).map({ String(format: "%02x", $0) }).joined() == Self.digest else { return nil }
        self.init(text: String(decoding: file, as: UTF8.self))
    }

    /// The rules in `text`, one a line up to its first space, with `//` comments. Nil if any isn't a rule.
    init?(text: String) {
        for line in text.utf8.split(separator: UInt8(ascii: "\n")) {
            var rule = String(decoding: line.prefix { $0 > UInt8(ascii: " ") }, as: UTF8.self)
            guard !rule.isEmpty, !rule.hasPrefix("//") else { continue }
            let kind: WritableKeyPath<Self, Set<String>>
            if rule.hasPrefix("*.") {
                kind = \.wildcards
                rule.removeFirst(2)
            } else if rule.hasPrefix("!") {
                kind = \.exceptions
                rule.removeFirst()
            } else {
                kind = \.suffixes
            }
            guard let name = Self.ascii(rule) else { return nil }
            self[keyPath: kind].insert(name)
        }
    }

    /// The part of `domain` its owner registered: the longest suffix that applies and one label more, in ASCII form. Nil
    /// for a suffix itself, and for anything that isn't a host name.
    func mainDomain(of domain: String) -> String? {
        guard let domain = Self.ascii(domain) else { return nil }
        let labels = domain.split(separator: ".")
        // The domain, then each of its parents.
        let names = labels.indices.map { labels[$0...].joined(separator: ".") }
        if let exception = names.first(where: exceptions.contains) { return exception }
        // A top-level domain that isn't listed is a suffix too, by the list's own algorithm.
        let suffix = names.indices.first { index in
            suffixes.contains(names[index]) || (index + 1 < names.count && wildcards.contains(names[index + 1]))
        } ?? names.count - 1
        return suffix > 0 ? names[suffix - 1] : nil
    }

    /// Whether the last part of `host`, in ASCII form, is a top-level domain on the list, which has every public one.
    func hasListedTopLevel(_ host: String) -> Bool {
        host.split(separator: ".").last.map(String.init).map { suffixes.contains($0) || wildcards.contains($0) } ?? false
    }

    /// `name` in lower case, with each label in another script in its ASCII form, such as `xn--p1ai`. Nil if it isn't a
    /// host name.
    static func ascii(_ name: String) -> String? {
        var ascii = name.lowercased()
        if !ascii.utf8.allSatisfy({ $0 < 0x80 }) {
            var url = URLComponents()
            url.host = ascii
            ascii = url.encodedHost ?? ""
        }
        return TrackerHosts.isPlainHost(ascii) ? ascii : nil
    }
}
