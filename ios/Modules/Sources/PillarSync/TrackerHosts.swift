import Foundation

/// The hosts whose images never load (FR-25, decision 0063): mail-sending services' tracking domains, from
/// `TrackerHosts.txt` beside this file. A host on the list blocks itself and every subdomain of it.
public struct TrackerHosts: Equatable, Sendable {
    /// Lower-case host names, each made only of letters, digits, `.` and `-`. A one-label name such as `localhost`
    /// is allowed (the tests use it); the shipped list has none (`theShippedListHasAtLeastFifteenHosts`).
    let hosts: [String]

    /// The list from `text`, a host a line, with `#` comments. A line that isn't a plain host name is skipped.
    public init(text: String) {
        var seen = Set<String>()
        hosts = text.split(whereSeparator: \.isNewline).compactMap { line in
            let host = line.prefix { $0 != "#" }.trimmingCharacters(in: .whitespaces).lowercased()
            guard Self.isPlainHost(host), seen.insert(host).inserted else { return nil }
            return host
        }
    }

    #if DEBUG
    /// Tests: a list of these hosts, read as the file is.
    package init(_ hosts: [String]) {
        self.init(text: hosts.joined(separator: "\n"))
    }
    #endif

    enum Failure: Error {
        /// The app has no `TrackerHosts.txt`, or it can't be read.
        case missing
    }

    static var file: URL? { Bundle.module.url(forResource: "TrackerHosts", withExtension: "txt") }

    /// The list the app ships. Throws if the file is missing, so a mail is never loaded without it.
    public static func bundled() throws -> TrackerHosts {
        guard let url = file, let text = try? String(contentsOf: url, encoding: .utf8) else { throw Failure.missing }
        return TrackerHosts(text: text)
    }

    /// Whether `host` is a listed host or a subdomain of one: `t.awstrack.me` is, `notawstrack.me` isn't. A trailing
    /// dot (`awstrack.me.`) is ignored.
    public func contains(host: String) -> Bool {
        var host = host.lowercased()
        while host.hasSuffix(".") { host.removeLast() }
        return hosts.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    /// Whether `host` is made only of dot-separated labels of lower-case letters, digits and inner hyphens.
    package static func isPlainHost(_ host: String) -> Bool {
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        return labels.allSatisfy { label in
            !label.isEmpty && !label.hasPrefix("-") && !label.hasSuffix("-")
                && label.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-" }
        }
    }
}

/// Whether a remote image may be fetched. The app extends this with which of a mail's images load.
public enum RemoteImages {
    /// Whether `url` is one an image may be fetched from: `https` at a host not on the list. `RemoteImageFetcher`
    /// asks again before every request and every redirect.
    public static func allows(_ url: URL, trackers: TrackerHosts) -> Bool {
        guard url.scheme?.lowercased() == "https", let host = url.host(percentEncoded: false), !host.isEmpty
        else { return false }
        return !trackers.contains(host: host)
    }
}
