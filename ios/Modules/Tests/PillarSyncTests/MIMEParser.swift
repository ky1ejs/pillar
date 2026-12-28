import Foundation
import PillarStore
@testable import PillarSync

/// A small MIME reader for the builder's tests, written apart from the builder so a round trip checks it against a
/// second reading of the RFCs: CRLF lines, folded headers, RFC 2047 encoded words (B and Q), RFC 2231 parameters,
/// 7bit, quoted-printable and base64 bodies, and `multipart/mixed`. It fails the test (by throwing) on what it
/// doesn't expect rather than guessing.
struct ParsedEntity {
    enum ParseError: Error { case malformed(String) }

    /// Header fields in order, unfolded, values as written (encoded words not decoded).
    var headers: [(name: String, value: String)]
    /// The raw header lines, CRLF removed, to check their lengths.
    var headerLines: [String]
    /// The body as written, before any transfer decoding.
    var rawBody: String

    init(_ data: Data) throws {
        guard let text = String(data: data, encoding: .utf8) else { throw ParseError.malformed("not UTF-8") }
        try self.init(text)
    }

    init(_ text: String) throws {
        // Every line break is CRLF: a lone CR or LF is an error.
        let withoutCRLF = text.replacingOccurrences(of: "\r\n", with: "")
        if withoutCRLF.contains("\r") || withoutCRLF.contains("\n") { throw ParseError.malformed("bare CR or LF") }
        guard let split = text.range(of: "\r\n\r\n") else { throw ParseError.malformed("no blank line after headers") }
        headerLines = text[..<split.lowerBound].components(separatedBy: "\r\n")
        rawBody = String(text[split.upperBound...])
        headers = []
        for line in headerLines {
            if line.hasPrefix(" ") || line.hasPrefix("\t") {
                guard !headers.isEmpty else { throw ParseError.malformed("continuation first") }
                headers[headers.count - 1].value += line
            } else {
                guard let colon = line.firstIndex(of: ":") else { throw ParseError.malformed("header without colon") }
                headers.append((String(line[..<colon]), String(line[line.index(after: colon)...])))
            }
        }
        headers = headers.map { ($0.name, $0.value.trimmingCharacters(in: .whitespaces)) }
    }

    func values(_ name: String) -> [String] {
        headers.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }.map(\.value)
    }

    /// The one value of a header, nil when absent. Throws when it appears more than once.
    func header(_ name: String) throws -> String? {
        let all = values(name)
        guard all.count <= 1 else { throw ParseError.malformed("\(name) appears \(all.count) times") }
        return all.first
    }

    func decodedHeader(_ name: String) throws -> String? {
        try header(name).map(MIMEDecoding.decodeEncodedWords)
    }

    func addresses(_ name: String) throws -> [EmailAddress] {
        guard let value = try header(name) else { return [] }
        return EmailAddressParser.list(value).map {
            EmailAddress(name: MIMEDecoding.decodeEncodedWords($0.name), address: $0.address)
        }
    }

    /// The `Content-Type` as its lowercased type and decoded parameters.
    func contentType() throws -> (type: String, parameters: [String: String]) {
        let value = try header("Content-Type") ?? "text/plain; charset=us-ascii"
        return try MIMEDecoding.parameterized(value)
    }

    /// The body with its transfer encoding undone.
    func decodedBody() throws -> Data {
        let encoding = (try header("Content-Transfer-Encoding") ?? "7bit").lowercased()
        switch encoding {
        case "7bit", "8bit":
            return Data(rawBody.utf8)
        case "quoted-printable":
            return try MIMEDecoding.quotedPrintable(rawBody)
        case "base64":
            let joined = rawBody.replacingOccurrences(of: "\r\n", with: "")
            guard let data = Data(base64Encoded: joined) else { throw ParseError.malformed("bad base64") }
            return data
        default:
            throw ParseError.malformed("transfer encoding \(encoding)")
        }
    }

    /// The parts of a `multipart/*` body, each without the CRLF that belongs to the delimiter after it.
    func parts() throws -> [ParsedEntity] {
        guard let boundary = try contentType().parameters["boundary"] else {
            throw ParseError.malformed("no boundary")
        }
        let delimiter = "--" + boundary
        let body = "\r\n" + rawBody
        guard let close = body.range(of: "\r\n" + delimiter + "--") else { throw ParseError.malformed("no close") }
        let sections = body[..<close.lowerBound].components(separatedBy: "\r\n" + delimiter + "\r\n")
        return try sections.dropFirst().map { try ParsedEntity($0) }
    }

    /// Every line of the whole entity as written, header and body, CRLF removed.
    var allLines: [String] { headerLines + rawBody.components(separatedBy: "\r\n") }
}

enum MIMEDecoding {
    /// Decodes RFC 2047 encoded words in UTF-8 (B or Q), dropping the whitespace between two adjacent words.
    static func decodeEncodedWords(_ value: String) -> String {
        let pattern = /=\?([^?]+)\?([BbQq])\?([^?]*)\?=/
        var output = ""
        var rest = Substring(value)
        var lastWasWord = false
        while let match = rest.firstMatch(of: pattern) {
            let between = rest[..<match.range.lowerBound]
            if !(lastWasWord && between.allSatisfy(\.isWhitespace)) { output += between }
            let charset = match.output.1.lowercased()
            let payload = String(match.output.3)
            var bytes: Data?
            if match.output.2.lowercased() == "b" {
                bytes = Data(base64Encoded: payload)
            } else {
                bytes = try? quotedPrintable(payload.replacingOccurrences(of: "_", with: " "))
            }
            if charset == "utf-8", let bytes, let text = String(data: bytes, encoding: .utf8) {
                output += text
                lastWasWord = true
            } else {
                output += rest[match.range]
                lastWasWord = false
            }
            rest = rest[match.range.upperBound...]
        }
        return output + rest
    }

    static func quotedPrintable(_ text: String) throws -> Data {
        var bytes: [UInt8] = []
        let source = Array(text.replacingOccurrences(of: "=\r\n", with: "").utf8)
        var index = 0
        while index < source.count {
            if source[index] == UInt8(ascii: "=") {
                guard index + 2 < source.count,
                      let byte = UInt8(String(decoding: source[(index + 1)...(index + 2)], as: UTF8.self), radix: 16)
                else { throw ParsedEntity.ParseError.malformed("bad quoted-printable escape") }
                bytes.append(byte)
                index += 3
            } else {
                bytes.append(source[index])
                index += 1
            }
        }
        return Data(bytes)
    }

    /// Splits `type/subtype; a=b; c="d"` into the lowercased type and its parameters, joining RFC 2231 sections
    /// (`name*0*=`, `name*1*=`) and decoding their percent-encoded UTF-8.
    static func parameterized(_ value: String) throws -> (type: String, parameters: [String: String]) {
        var items: [String] = []
        var current = ""
        var inQuotes = false
        var escaped = false
        for character in value {
            if escaped { escaped = false } else if character == "\\" && inQuotes { escaped = true }
            else if character == "\"" { inQuotes.toggle() }
            else if character == ";" && !inQuotes { items.append(current); current = ""; continue }
            current.append(character)
        }
        items.append(current)

        let type = items[0].trimmingCharacters(in: .whitespaces).lowercased()
        var plain: [String: String] = [:]
        var sections: [String: [(Int, String, Bool)]] = [:]
        for item in items.dropFirst() {
            let pair = item.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard pair.count == 2 else { throw ParsedEntity.ParseError.malformed("parameter \(item)") }
            var key = pair[0].lowercased()
            var raw = pair[1]
            if raw.hasPrefix("\"") && raw.hasSuffix("\"") && raw.count >= 2 {
                raw = String(raw.dropFirst().dropLast())
                    .replacingOccurrences(of: "\\\"", with: "\"").replacingOccurrences(of: "\\\\", with: "\\")
            }
            guard key.contains("*") else { plain[key] = raw; continue }
            let isEncoded = key.hasSuffix("*")
            if isEncoded { key.removeLast() }
            let pieces = key.split(separator: "*")
            let base = String(pieces[0])
            let number = pieces.count > 1 ? Int(pieces[1]) ?? 0 : 0
            sections[base, default: []].append((number, raw, isEncoded))
        }
        for (base, list) in sections {
            var bytes = Data()
            for (number, raw, isEncoded) in list.sorted(by: { $0.0 < $1.0 }) {
                var text = raw
                if number == 0 && isEncoded {
                    let fields = raw.split(separator: "'", maxSplits: 2, omittingEmptySubsequences: false)
                    guard fields.count == 3, fields[0].lowercased() == "utf-8" else {
                        throw ParsedEntity.ParseError.malformed("RFC 2231 charset")
                    }
                    text = String(fields[2])
                }
                if isEncoded {
                    guard let decoded = percentBytes(text) else {
                        throw ParsedEntity.ParseError.malformed("RFC 2231 escape")
                    }
                    bytes.append(decoded)
                } else {
                    bytes.append(Data(text.utf8))
                }
            }
            plain[base] = String(data: bytes, encoding: .utf8)
        }
        return (type, plain)
    }

    /// Percent-decodes to bytes, whatever they spell, so a section that ends inside a character still decodes.
    private static func percentBytes(_ text: String) -> Data? {
        var bytes: [UInt8] = []
        let source = Array(text.utf8)
        var index = 0
        while index < source.count {
            if source[index] == UInt8(ascii: "%") {
                guard index + 2 < source.count,
                      let byte = UInt8(String(decoding: source[(index + 1)...(index + 2)], as: UTF8.self), radix: 16)
                else { return nil }
                bytes.append(byte)
                index += 3
            } else {
                bytes.append(source[index])
                index += 1
            }
        }
        return Data(bytes)
    }
}
