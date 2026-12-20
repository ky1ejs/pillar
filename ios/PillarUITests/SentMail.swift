import Foundation

/// A raw RFC 5322 message the fake Gmail took, as `fake-gmail-sent` hands it over: its unfolded headers, its body as
/// sent (the text part's, for a message with attachments), and its attachments with their names, types and decoded
/// bytes. Reads only what the app's `MIMEBuilder` writes: base64 attachments with quoted or RFC 2231 filenames.
struct SentMail {
    struct Attachment {
        var filename: String
        var mimeType: String
        var data: Data
    }

    private let headers: [(name: String, value: String)]
    let body: String
    let attachments: [Attachment]

    init?(_ raw: String) {
        guard let (headers, body) = Self.split(raw) else { return nil }
        self.headers = headers
        guard let type = Self.value("Content-Type", in: headers), type.lowercased().hasPrefix("multipart/mixed"),
              let boundary = Self.parameters(type)["boundary"]
        else {
            self.body = body.trimmingCharacters(in: .newlines)
            attachments = []
            return
        }
        var text = ""
        var attachments: [Attachment] = []
        // Each part starts with the CRLF after its delimiter, which Swift counts as one character.
        for section in body.components(separatedBy: "--\(boundary)").dropFirst() where !section.hasPrefix("--") {
            guard let (partHeaders, partBody) = Self.split(String(section.dropFirst())) else { return nil }
            let disposition = Self.value("Content-Disposition", in: partHeaders) ?? ""
            guard disposition.lowercased().hasPrefix("attachment") else {
                text = partBody
                continue
            }
            guard let data = Data(base64Encoded: partBody.replacingOccurrences(of: "\r\n", with: "")),
                  let filename = Self.filename(Self.parameters(disposition))
            else { return nil }
            let type = Self.value("Content-Type", in: partHeaders) ?? ""
            attachments.append(Attachment(
                filename: filename, mimeType: String(type.split(separator: ";").first ?? "")
                    .trimmingCharacters(in: .whitespaces),
                data: data))
        }
        self.body = text.trimmingCharacters(in: .newlines)
        self.attachments = attachments
    }

    func header(_ name: String) -> String? { Self.value(name, in: headers) }

    private static func split(_ text: String) -> ([(name: String, value: String)], String)? {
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

    /// A header value's parameters by lowercased name, quotes removed.
    private static func parameters(_ value: String) -> [String: String] {
        var parameters: [String: String] = [:]
        for field in value.split(separator: ";").dropFirst() {
            let pair = field.trimmingCharacters(in: .whitespaces).split(separator: "=", maxSplits: 1).map(String.init)
            if pair.count == 2 {
                parameters[pair[0].lowercased()] = pair[1].trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            }
        }
        return parameters
    }

    /// `filename`, or RFC 2231's `filename*` or numbered `filename*N*` sections in UTF-8, percent-decoded.
    private static func filename(_ parameters: [String: String]) -> String? {
        if let plain = parameters["filename"] { return plain }
        var sections = parameters["filename*"].map { [$0] } ?? []
        var index = 0
        while let section = parameters["filename*\(index)*"] {
            sections.append(section)
            index += 1
        }
        var encoded = sections.joined()
        guard encoded.lowercased().hasPrefix("utf-8''") else { return nil }
        encoded.removeFirst("utf-8''".count)
        return encoded.removingPercentEncoding
    }
}

/// Made-up bytes the app's fixtures serve, kept in step with `FakeGmailServer.logo` and
/// `ComposeModel.attachTestFile()`.
enum FixtureBytes {
    /// A 160 by 48 PNG of green and yellow stripes.
    static let logo = Data(base64Encoded: """
        iVBORw0KGgoAAAANSUhEUgAAAKAAAAAwCAIAAAAZy+Y5AAAAkElEQVR42u3bMQ0AIAxFwTpCBisGkIsXZDAzdiIpl/z5kfRmYq9uhRdOANgAG2ADbIAN\
        sF3AbY7Usg/ov+0DBgwAMADA+oD1AesD1gcM2IEAAwAMALA+YH3A+oABOxBgAIABANYHrA9YH7A+YMAOBBgAYH3A+oD1AesDBuxAtYB9kfbD3wAb\
        YANsgA2wAf5oB8fOqsK6DuDNAAAAAElFTkSuQmCC
        """)!
    /// The text file `attachTestFile()` attaches first, as "Café notes.txt".
    static let notes = Data("Made-up notes for the spring fair.\nStalls open at ten.\n".utf8)
}
