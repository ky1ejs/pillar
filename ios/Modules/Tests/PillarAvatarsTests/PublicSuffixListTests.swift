import Foundation
import Testing
@testable import PillarAvatars

/// Which part of a domain its owner registered, by the Public Suffix List the app ships (decision 0109). The rules are
/// the real list's; the names under them are made up.
struct PublicSuffixListTests {
    private static let cases: [(domain: String, main: String?)] = [
        // Plain rules, and mixed case.
        ("com", nil), ("shop.com", "shop.com"), ("news.shop.com", "shop.com"), ("A.News.SHOP.Com", "shop.com"),
        ("co.uk", nil), ("example.co.uk", "example.co.uk"), ("news.shop.example.co.uk", "example.co.uk"),
        ("uk", nil), ("shop.uk", "shop.uk"),
        // A top-level domain that isn't listed.
        ("example", nil), ("shop.example", "shop.example"), ("k7f3.mail.shop.example", "shop.example"),
        // A wildcard, `*.kobe.jp` and `*.ck`, and its exceptions, `!city.kobe.jp` and `!www.ck`.
        ("jp", nil), ("c.kobe.jp", nil), ("b.c.kobe.jp", "b.c.kobe.jp"), ("a.b.c.kobe.jp", "b.c.kobe.jp"),
        ("city.kobe.jp", "city.kobe.jp"), ("www.city.kobe.jp", "city.kobe.jp"),
        ("ck", nil), ("test.ck", nil), ("b.test.ck", "b.test.ck"), ("a.b.test.ck", "b.test.ck"),
        ("www.ck", "www.ck"), ("www.www.ck", "www.ck"),
        // Rules of several lengths under one top-level domain.
        ("ac.jp", nil), ("test.ac.jp", "test.ac.jp"), ("kyoto.jp", nil), ("test.kyoto.jp", "test.kyoto.jp"),
        ("ide.kyoto.jp", nil), ("b.ide.kyoto.jp", "b.ide.kyoto.jp"), ("a.b.ide.kyoto.jp", "b.ide.kyoto.jp"),
        ("k12.ak.us", nil), ("test.k12.ak.us", "test.k12.ak.us"), ("www.test.k12.ak.us", "test.k12.ak.us"),
        // The private section.
        ("github.io", nil), ("someone.github.io", "someone.github.io"), ("mail.someone.github.io", "someone.github.io"),
        ("blogspot.com", nil), ("someone.blogspot.com", "someone.blogspot.com"),
        // Written in their own script or in ASCII, they are the same.
        ("\u{516C}\u{53F8}.cn", nil), ("shop.\u{516C}\u{53F8}.cn", "shop.xn--55qx5d.cn"),
        ("xn--55qx5d.cn", nil), ("www.shop.xn--55qx5d.cn", "shop.xn--55qx5d.cn"),
        ("\u{4E2D}\u{56FD}", nil), ("xn--fiqs8s", nil), ("a.shop.xn--fiqs8s", "shop.xn--fiqs8s"),
        ("sh\u{F6}p.example.co.uk", "example.co.uk"), ("a.SH\u{D6}P.co.uk", "xn--shp-tna.co.uk"),
        // Not host names.
        ("", nil), (".com", nil), ("shop..com", nil), ("shop.com.", nil), ("a b.com", nil), ("shop.com:443", nil),
    ]

    @Test func theMainDomainIsTheSuffixAndOneLabel() throws {
        let list = try #require(PublicSuffixList.bundled)
        for (domain, main) in Self.cases {
            #expect(list.mainDomain(of: domain) == main, "\(domain)")
        }
    }

    /// DNS allows a name 253 bytes. A longer one is no host, in its own script or in ASCII, and costs nothing to look up,
    /// however many labels it has.
    @Test func aNameTooLongForDNSHasNoMainDomain() throws {
        let list = try #require(PublicSuffixList.bundled)
        func labels(_ count: Int, _ label: String = "a") -> String { String(repeating: label + ".", count: count) }
        let longest = labels(120) + "ashop.example"
        #expect(longest.utf8.count == 253 && list.mainDomain(of: longest) == "ashop.example")
        let wide = labels(60, "\u{516C}") + "shop.example"
        #expect(wide.utf8.count == 252 && list.mainDomain(of: labels(20, "\u{516C}") + "shop.example") == "shop.example")
        for name in [labels(121) + "shop.example", wide, labels(2_000) + "shop.example"] {
            #expect(list.mainDomain(of: name) == nil && !list.isUnderPrivateSuffix(name), "\(name.utf8.count) bytes")
        }
    }

    /// Every rule in the file is read and never gives a suffix as a main domain.
    @Test func noSuffixInTheFileHasAMainDomain() throws {
        let text = String(decoding: try Self.file, as: UTF8.self)
        let rules = text.split(whereSeparator: \.isNewline).filter { !$0.hasPrefix("//") }.map(String.init)
        #expect(rules.count > 10_000)
        let list = try #require(PublicSuffixList.bundled)
        for rule in rules {
            if rule.hasPrefix("!") {
                let name = String(rule.dropFirst())
                #expect(list.mainDomain(of: name) == name, "\(rule)")
            } else {
                #expect(list.mainDomain(of: rule.replacingOccurrences(of: "*", with: "any")) == nil, "\(rule)")
            }
        }
    }

    /// Each rule is told by its section: a name under a private one was handed out by a service, and a name under any other is
    /// a registered domain.
    @Test func aRulesSectionTellsWhetherAServiceHandsOutNamesUnderIt() throws {
        let text = String(decoding: try Self.file, as: UTF8.self)
        let list = try #require(PublicSuffixList.bundled)
        var isPrivate = false, privateRules = 0, otherRules = 0
        for line in text.split(whereSeparator: \.isNewline) {
            if line == "// ===BEGIN PRIVATE DOMAINS===" { isPrivate = true }
            if line == "// ===END PRIVATE DOMAINS===" { isPrivate = false }
            guard !line.hasPrefix("//") else { continue }
            let name = line.hasPrefix("!")
                ? String(line.dropFirst()) : "k7f3." + line.replacingOccurrences(of: "*", with: "any")
            #expect(list.isUnderPrivateSuffix(name) == isPrivate, "\(line)")
            if isPrivate { privateRules += 1 } else { otherRules += 1 }
        }
        #expect(privateRules > 2_000 && otherRules > 5_000)
        #expect(list.isUnderPrivateSuffix("a.mail.k7f3.github.io"))
        for domain in ["shop.example", "mail.shop.co.uk", "com", "github.io", "not a host"] {
            #expect(!list.isUnderPrivateSuffix(domain), "\(domain)")
        }
    }

    /// Without the end of the file, or with one rule gone, a shared suffix would look like a company's domain.
    @Test func aDamagedFileIsNoList() throws {
        let file = try Self.file
        #expect(PublicSuffixList(file: file) != nil)
        #expect(PublicSuffixList(file: file.prefix(file.count / 2)) == nil)
        #expect(PublicSuffixList(file: Data()) == nil)
        let changed = String(decoding: file, as: UTF8.self).replacingOccurrences(of: "\nco.uk\n", with: "\n")
        #expect(changed.utf8.count == file.count - 6)
        #expect(PublicSuffixList(file: Data(changed.utf8)) == nil)
        #expect(PublicSuffixList(text: "com\nnot/a/rule\n") == nil)
    }

    /// The licence asks for the notice, and decision 0109 names this date and commit.
    @Test func theFileNamesItsLicenceDateAndCommit() throws {
        let top = String(decoding: try Self.file.prefix(1_000), as: UTF8.self)
        #expect(top.contains("Mozilla Public\n// License, v. 2.0"))
        #expect(top.contains("// VERSION: 2026-12-23_14-22-00_UTC\n// COMMIT: fb7b2f6c14cfb03225337305b59adbc9a0fadc1e\n"))
    }

    /// The shared mailbox check matches a listed domain and everything below it (decision 0099). That covers every sender
    /// whose main domain is listed, since each listed domain but one is a main domain. The other, Apple's relay for
    /// hidden addresses, is below a main domain that isn't shared.
    @Test func aSenderWhoseMainDomainIsASharedMailboxIsNoCompany() throws {
        let list = try #require(PublicSuffixList.bundled), shared = try #require(SharedMailboxDomains.bundled)
        let domains = try SharedMailboxDomainsTests.lines
        #expect(!domains.isEmpty)
        for domain in domains {
            let main = domain == "privaterelay.appleid.com" ? "appleid.com" : domain
            #expect(list.mainDomain(of: "a.mail." + domain) == main, "\(domain)")
            #expect(shared.contains(domain) && shared.contains("a.mail." + domain), "\(domain)")
        }
        #expect(!shared.contains("appleid.com"))
    }

    private static var file: Data {
        get throws {
            try Data(contentsOf: #require(PublicSuffixList.file))
        }
    }
}
