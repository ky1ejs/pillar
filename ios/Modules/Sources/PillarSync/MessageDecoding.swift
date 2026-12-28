import Foundation
import PillarStore

// Turns Gmail's API shapes into the store's models.

extension GmailMessage {
    /// The message as the store keeps it: ids, labels, date, snippet and the headers the app shows or replies with.
    var storeMessage: Message {
        let headers = payload?.headers ?? []
        func header(_ name: String) -> String? {
            headers.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
        }
        let from = header("From").map(EmailAddressParser.list).flatMap(\.first)
            ?? EmailAddress(address: header("From") ?? "")
        return Message(
            id: id,
            threadID: threadId,
            internalDate: Date(timeIntervalSince1970: TimeInterval(Int64(internalDate ?? "") ?? 0) / 1000),
            labelIDs: Set(labelIds ?? []),
            snippet: snippet ?? "",
            headers: MessageHeaders(
                subject: header("Subject") ?? "",
                from: from,
                to: header("To").map(EmailAddressParser.list) ?? [],
                cc: header("Cc").map(EmailAddressParser.list) ?? [],
                replyTo: header("Reply-To").map(EmailAddressParser.list) ?? [],
                rfc822MessageID: header("Message-ID"),
                inReplyTo: header("In-Reply-To"),
                references: header("References")
            ),
            dmarcVerdict: AuthenticationResults.dmarcVerdict(headers: headers, from: from)
        )
    }

    /// The body's leaf parts in order, each with its Content-ID and whether it is inline. Text and HTML parts carry
    /// their decoded text. Other parts, attachments included, carry their metadata (type, filename, attachment id,
    /// size), and their bytes when Gmail sent them inside the message rather than behind an attachment id.
    var bodyParts: [MessagePart] {
        var parts: [MessagePart] = []
        if let payload { Self.collectLeaves(payload, into: &parts) }
        return parts
    }

    private static func collectLeaves(_ part: GmailMessagePart, into parts: inout [MessagePart]) {
        if let children = part.parts, !children.isEmpty {
            for child in children { collectLeaves(child, into: &parts) }
            return
        }
        let mimeType = (part.mimeType ?? "application/octet-stream").lowercased()
        let data = part.body?.data.flatMap(Data.init(base64URLEncoded:))
        let isText = mimeType == "text/plain" || mimeType == "text/html"
        let filename = part.filename.flatMap { $0.isEmpty ? nil : $0 }
        // A text part with no filename is body text, kept as text. Any other part keeps the bytes Gmail sent with
        // it, since a part with no attachment id can't be fetched on its own later.
        let isBodyText = isText && filename == nil
        parts.append(MessagePart(
            partID: part.partId ?? "",
            mimeType: mimeType,
            filename: filename,
            text: isText ? data.map { decodeText($0, charset: charset(of: part), isHTML: mimeType == "text/html") } : nil,
            attachmentID: part.body?.attachmentId,
            size: part.body?.size ?? data?.count ?? 0,
            contentID: contentID(of: part),
            isInline: dispositionType(of: part) == "inline",
            inlineData: isBodyText ? nil : data
        ))
    }

    /// The value of the part's header `name`, matched without regard to case.
    private static func header(_ name: String, of part: GmailMessagePart) -> String? {
        part.headers?.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    /// The part's `Content-ID` without its angle brackets, or nil when it has none or an empty one.
    private static func contentID(of part: GmailMessagePart) -> String? {
        guard var value = header("Content-ID", of: part)?.trimmingCharacters(in: .whitespacesAndNewlines) else {
            return nil
        }
        if value.hasPrefix("<") && value.hasSuffix(">") && value.count >= 2 {
            value = String(value.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
        }
        return value.isEmpty ? nil : value
    }

    /// The type of the part's `Content-Disposition`, lowercased: `inline`, `attachment`, or nil with no header.
    private static func dispositionType(of part: GmailMessagePart) -> String? {
        header("Content-Disposition", of: part)?.split(separator: ";", maxSplits: 1).first?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// The `charset` parameter of the part's `Content-Type` header.
    private static func charset(of part: GmailMessagePart) -> String? {
        guard let contentType = header("Content-Type", of: part) else { return nil }
        for parameter in contentType.split(separator: ";").dropFirst() {
            let pair = parameter.split(separator: "=", maxSplits: 1).map {
                $0.trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "\"")))
            }
            if pair.count == 2, pair[0].lowercased() == "charset" { return pair[1] }
        }
        return nil
    }

    /// Gmail has undone the transfer encoding, not the charset, so the bytes are in whatever charset the sender
    /// used, which the label doesn't always name (PILLAR-126, decision 0060). In order, the first that decodes:
    /// 1. UTF-8, when the bytes hold anything past ASCII and are valid UTF-8, whatever the label says: other
    ///    charsets' text is almost never valid UTF-8 by chance, and mail labelled Latin-1 that is UTF-8 is common.
    /// 2. The part's charset, with Latin-1 and ASCII read as Windows-1252, as browsers read them (WHATWG Encoding),
    ///    since senders label Windows-1252's curly quotes and dashes as Latin-1.
    /// 3. For HTML, the charset its own `<meta>` names, for a part whose header names none, or one its bytes don't decode in; a label that decodes them, even wrongly, wins.
    /// 4. UTF-8, then Windows-1252, then Latin-1, which decodes any bytes.
    private static func decodeText(_ data: Data, charset: String?, isHTML: Bool) -> String {
        if data.contains(where: { $0 >= 0x80 }), let text = String(data: data, encoding: .utf8) { return text }
        let named = [charset, isHTML ? metaCharset(in: data) : nil].compactMap { $0 }.compactMap(encoding(named:))
        for encoding in named + [.utf8, .windowsCP1252, .isoLatin1] {
            if let text = String(data: data, encoding: encoding) { return text }
        }
        return ""
    }

    /// The encoding an IANA charset name stands for, as `decodeText` reads it; nil for a name Foundation doesn't know.
    private static func encoding(named charset: String) -> String.Encoding? {
        let name = charset.trimmingCharacters(in: .whitespaces).lowercased()
        let windows1252 = ["iso-8859-1", "iso8859-1", "latin1", "l1", "iso_8859-1", "us-ascii", "ascii", "cp819"]
        if windows1252.contains(name) { return .windowsCP1252 }
        let cfEncoding = CFStringConvertIANACharSetNameToEncoding(name as CFString)
        guard cfEncoding != kCFStringEncodingInvalidId else { return nil }
        return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cfEncoding))
    }

    /// The charset an HTML document's `<meta charset>` or `<meta http-equiv="Content-Type">` names in its first
    /// 1024 bytes, read as ASCII, as a browser looks for it.
    private static func metaCharset(in data: Data) -> String? {
        let head = String(decoding: data.prefix(1024).map { $0 < 0x80 ? $0 : 0x20 }, as: UTF8.self)
        guard let match = metaCharsetPattern.firstMatch(in: head, range: NSRange(head.startIndex..., in: head)),
              let range = Range(match.range(at: 1), in: head) else { return nil }
        return String(head[range])
    }

    private static let metaCharsetPattern = try! NSRegularExpression(
        pattern: #"<meta\b[^>]*?\bcharset\s*=\s*["']?\s*([A-Za-z0-9_.:-]+)"#, options: [.caseInsensitive])
}

extension GmailLabel {
    var storeLabel: Label {
        Label(id: id, name: name, kind: type == "user" ? .user : .system)
    }
}

extension GmailSendAs {
    var storeAddress: SendAsAddress {
        SendAsAddress(
            address: sendAsEmail, displayName: displayName ?? "", isPrimary: isPrimary ?? false,
            isDefault: isDefault ?? false, verificationStatus: verificationStatus)
    }
}

extension Data {
    /// Decodes base64url (RFC 4648 section 5), with or without padding, as Gmail sends body data.
    init?(base64URLEncoded string: String) {
        var base64 = string.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        self.init(base64Encoded: base64)
    }
}

/// Parses address headers such as `"Fernsby, Ada" <ada@example.com>, bruno@example.com`.
enum EmailAddressParser {
    static func list(_ header: String) -> [EmailAddress] {
        splitAddresses(header).compactMap(address)
    }

    /// Splits on commas outside quotes and angle brackets.
    private static func splitAddresses(_ header: String) -> [String] {
        var items: [String] = []
        var current = ""
        var inQuotes = false, inAngle = false, escaped = false
        for character in header {
            if escaped {
                escaped = false
            } else if character == "\\" && inQuotes {
                escaped = true
            } else if character == "\"" {
                inQuotes.toggle()
            } else if !inQuotes && character == "<" {
                inAngle = true
            } else if !inQuotes && character == ">" {
                inAngle = false
            } else if !inQuotes && !inAngle && character == "," {
                items.append(current)
                current = ""
                continue
            }
            current.append(character)
        }
        items.append(current)
        return items
    }

    private static func address(_ item: String) -> EmailAddress? {
        let trimmed = item.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let open = trimmed.lastIndex(of: "<"), let close = trimmed.lastIndex(of: ">"), open < close else {
            return EmailAddress(address: trimmed)
        }
        var name = trimmed[..<open].trimmingCharacters(in: .whitespaces)
        if name.count >= 2, name.hasPrefix("\""), name.hasSuffix("\"") {
            name = String(name.dropFirst().dropLast())
                .replacingOccurrences(of: "\\\"", with: "\"").replacingOccurrences(of: "\\\\", with: "\\")
        }
        let address = trimmed[trimmed.index(after: open)..<close].trimmingCharacters(in: .whitespaces)
        return EmailAddress(name: name, address: address)
    }
}
