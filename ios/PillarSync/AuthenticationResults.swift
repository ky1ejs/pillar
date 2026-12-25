import Foundation
import PillarStore

/// Reads Gmail's DMARC result from a message's `Authentication-Results` headers (RFC 8601, decision 0097).
///
/// Anyone can write such a header into the mail they send, so only Gmail's own counts: the first one whose
/// authserv-id is `mx.google.com`. A receiving server puts its header at the top of the message (RFC 8601 section
/// 4.1), above anything the sender wrote. Gmail's header still quotes the sender in places, such as the envelope
/// address in SPF's comment, so the header is read by its grammar, not searched, and one that breaks the grammar or
/// gives more than one DMARC result is no pass.
enum AuthenticationResults {
    static let headerName = "Authentication-Results"
    private static let gmailServerID = "mx.google.com"

    /// Whether Gmail found that the message came from the domain of `from`, its From address.
    static func dmarcVerdict(headers: [GmailMessagePart.Header], from: EmailAddress) -> DMARCVerdict {
        for header in headers where header.name.caseInsensitiveCompare(headerName) == .orderedSame {
            let (statements, isWellFormed) = parse(header.value)
            guard let server = statements[0].first, server.isWord(gmailServerID) else { continue }
            guard isWellFormed, let domain = from.domain else { return .notPass }
            return isPass(statements, domain: domain) ? .pass : .notPass
        }
        return .unknown
    }

    private static func isPass(_ statements: [[Token]], domain: String) -> Bool {
        // The format's version may follow the server's id: 1, or none for the same.
        guard statements[0].count == 1 || (statements[0].count == 2 && statements[0][1].isWord("1")) else { return false }
        // A method may carry its version after a slash, which is 1 too.
        let results = statements.dropFirst().filter { statement in
            statement.first.map { $0.isWord("dmarc") || $0.isWord("dmarc/1") } ?? false
        }
        guard results.count == 1, let result = pairs(results[0]), result[0].value.lowercased() == "pass" else {
            return false
        }
        let domains = result.dropFirst().filter { $0.name == "header.from" }.map(\.value)
        return domains.count == 1 && EmailAddress.normalizedDomain(domains[0]) == domain
    }

    /// A result's `name=value` pairs, the method and its result first, names in lower case. Nil when it isn't made of
    /// such pairs.
    private static func pairs(_ statement: [Token]) -> [(name: String, value: String)]? {
        guard !statement.isEmpty, statement.count.isMultiple(of: 3) else { return nil }
        var pairs: [(name: String, value: String)] = []
        for start in stride(from: 0, to: statement.count, by: 3) {
            guard case .word(let name) = statement[start], statement[start + 1] == .equals,
                  case .word(let value) = statement[start + 2] else { return nil }
            pairs.append((name.lowercased(), value))
        }
        return pairs
    }

    private enum Token: Equatable {
        case word(String)
        case equals

        /// Whether this is the word `text`, given in lower case, in any case.
        func isWord(_ text: String) -> Bool {
            if case .word(let word) = self { word.lowercased() == text } else { false }
        }
    }

    /// Splits a header's value into its statements, at least one, which `;` separates. White space, line folds and
    /// comments only separate words, and a quoted string is part of a word. `isWellFormed` is false when a comment or
    /// a quoted string is left open, or a comment is closed that wasn't opened.
    ///
    /// It reads Unicode scalars, since a `Character` can join a delimiter to a combining mark after it.
    private static func parse(_ value: String) -> (statements: [[Token]], isWellFormed: Bool) {
        var statements: [[Token]] = [[]]
        var isWellFormed = true
        /// The word being read; nil between words.
        var word: String?
        var commentDepth = 0
        var isQuoted = false
        var isEscaped = false

        func add(_ token: Token?) {
            if let word { statements[statements.count - 1].append(.word(word)) }
            word = nil
            if let token { statements[statements.count - 1].append(token) }
        }

        for scalar in value.unicodeScalars {
            if isEscaped {
                isEscaped = false
                if isQuoted { word?.unicodeScalars.append(scalar) }
            } else if scalar == "\\", isQuoted || commentDepth > 0 {
                isEscaped = true
            } else if isQuoted {
                if scalar == "\"" { isQuoted = false } else { word?.unicodeScalars.append(scalar) }
            } else if scalar == "(" {
                add(nil)
                commentDepth += 1
            } else if scalar == ")" {
                if commentDepth == 0 { isWellFormed = false } else { commentDepth -= 1 }
            } else if commentDepth > 0 {
                continue
            } else if scalar == "\"" {
                word = word ?? ""
                isQuoted = true
            } else if scalar == ";" {
                add(nil)
                statements.append([])
            } else if scalar == "=" {
                add(.equals)
            } else if scalar.properties.isWhitespace {
                add(nil)
            } else {
                word = word ?? ""
                word?.unicodeScalars.append(scalar)
            }
        }
        add(nil)
        return (statements, isWellFormed && !isQuoted && commentDepth == 0)
    }
}
