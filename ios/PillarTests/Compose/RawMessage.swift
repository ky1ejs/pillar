import Foundation

/// A raw RFC 5322 message as the fake Gmail took it, read back for the compose tests: its unfolded headers, its body
/// as sent, and, for a `multipart/mixed` message, its text and its attachments with their names, types and decoded
/// bytes. Written apart from `MIMEBuilder`, so a round trip checks the builder against a second reading; it reads
/// only what the builder writes (base64 attachments, RFC 2231 or quoted filenames) and returns nil for anything else.
struct RawMessage {
    struct Attachment: Equatable {
        var filename: String
        var mimeType: String
        var data: Data
    }

    private let headers: [(name: String, value: String)]
    /// The whole body for a single part message; the text part's body for a multipart one.
    let body: String
    let attachments: [Attachment]

    init?(_ raw: String) {
        guard let (headers, body) = Self.split(raw) else { return nil }
        self.headers = headers
        guard let type = Self.value("Content-Type", in: headers), type.lowercased().hasPrefix("multipart/mixed"),
              let boundary = Self.parameter("boundary", in: type)
        else {
            self.body = body.trimmingCharacters(in: .newlines)
            attachments = []
            return
        }
        var text = ""
        var attachments: [Attachment] = []
        let sections = body.components(separatedBy: "--\(boundary)")
        // Before the first delimiter is the preamble; after the closing one, `--` and the epilogue.
        // Each part starts with the CRLF after its delimiter, which Swift counts as one character.
        for section in sections.dropFirst() where !section.hasPrefix("--") {
            guard let (partHeaders, partBody) = Self.split(String(section.dropFirst())) else { return nil }
            let partType = Self.value("Content-Type", in: partHeaders) ?? "text/plain"
            let disposition = Self.value("Content-Disposition", in: partHeaders) ?? ""
            if disposition.lowercased().hasPrefix("attachment") {
                guard Self.value("Content-Transfer-Encoding", in: partHeaders)?.lowercased() == "base64",
                      let data = Data(base64Encoded: partBody.replacingOccurrences(of: "\r\n", with: "")),
                      let filename = Self.filename(in: disposition)
                else { return nil }
                let mimeType = String(partType.split(separator: ";")[0]).trimmingCharacters(in: .whitespaces)
                attachments.append(Attachment(filename: filename, mimeType: mimeType, data: data))
            } else {
                text = partBody
            }
        }
        self.body = text.trimmingCharacters(in: .newlines)
        self.attachments = attachments
    }

    func header(_ name: String) -> String? { Self.value(name, in: headers) }

    private static func split(_ text: String) -> (headers: [(name: String, value: String)], body: String)? {
        guard let split = text.range(of: "\r\n\r\n") else { return nil }
        var headers: [(name: String, value: String)] = []
        for line in text[..<split.lowerBound].components(separatedBy: "\r\n") {
            if line.hasPrefix(" ") || line.hasPrefix("\t"), !headers.isEmpty {
                headers[headers.count - 1].value += line
            } else if let colon = line.firstIndex(of: ":") {
                headers.append((String(line[..<colon]), String(line[line.index(after: colon)...])))
            }
        }
        return (headers.map { ($0.name, $0.value.trimmingCharacters(in: .whitespaces)) }, String(text[split.upperBound...]))
    }

    private static func value(_ name: String, in headers: [(name: String, value: String)]) -> String? {
        headers.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    /// A quoted or plain parameter's value, such as a boundary.
    private static func parameter(_ name: String, in value: String) -> String? {
        for field in value.split(separator: ";").dropFirst() {
            let pair = field.trimmingCharacters(in: .whitespaces).split(separator: "=", maxSplits: 1).map(String.init)
            guard pair.count == 2, pair[0].lowercased() == name else { continue }
            return pair[1].trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        }
        return nil
    }

    /// The filename of a `Content-Disposition`: `filename="..."`, or RFC 2231's `filename*=utf-8''...` or its
    /// numbered sections `filename*0*=utf-8''...; filename*1*=...`, percent-decoded.
    private static func filename(in disposition: String) -> String? {
        var sections: [Int: String] = [:]
        for field in disposition.split(separator: ";").dropFirst() {
            let pair = field.trimmingCharacters(in: .whitespaces).split(separator: "=", maxSplits: 1).map(String.init)
            guard pair.count == 2 else { continue }
            let key = pair[0].lowercased()
            if key == "filename" { return pair[1].trimmingCharacters(in: CharacterSet(charactersIn: "\"")) }
            if key == "filename*" { sections[0] = pair[1] }
            if key.hasPrefix("filename*"), key.hasSuffix("*"),
               let index = Int(key.dropFirst("filename*".count).dropLast()) {
                sections[index] = pair[1]
            }
        }
        guard !sections.isEmpty else { return nil }
        var encoded = sections.keys.sorted().compactMap { sections[$0] }.joined()
        guard encoded.lowercased().hasPrefix("utf-8''") else { return nil }
        encoded.removeFirst("utf-8''".count)
        return encoded.removingPercentEncoding
    }
}
