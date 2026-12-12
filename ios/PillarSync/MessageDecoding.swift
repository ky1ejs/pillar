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
        return Message(
            id: id,
            threadID: threadId,
            internalDate: Date(timeIntervalSince1970: TimeInterval(Int64(internalDate ?? "") ?? 0) / 1000),
            labelIDs: Set(labelIds ?? []),
            snippet: snippet ?? "",
            headers: MessageHeaders(
                subject: header("Subject") ?? "",
                from: from ?? EmailAddress(address: header("From") ?? ""),
                to: header("To").map(EmailAddressParser.list) ?? [],
                cc: header("Cc").map(EmailAddressParser.list) ?? [],
                replyTo: header("Reply-To").map(EmailAddressParser.list) ?? [],
                rfc822MessageID: header("Message-ID"),
                inReplyTo: header("In-Reply-To"),
                references: header("References")
            )
        )
    }

    /// The body's leaf parts in order. Text and HTML parts carry their decoded text; other parts, attachments
    /// included, carry only their metadata (type, filename, attachment id, size).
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
        parts.append(MessagePart(
            partID: part.partId ?? "",
            mimeType: mimeType,
            filename: part.filename.flatMap { $0.isEmpty ? nil : $0 },
            text: isText ? data.map { decodeText($0, charset: charset(of: part)) } : nil,
            attachmentID: part.body?.attachmentId,
            size: part.body?.size ?? data?.count ?? 0
        ))
    }

    /// The `charset` parameter of the part's `Content-Type` header.
    private static func charset(of part: GmailMessagePart) -> String? {
        guard let contentType = part.headers?.first(where: {
            $0.name.caseInsensitiveCompare("Content-Type") == .orderedSame
        })?.value else { return nil }
        for parameter in contentType.split(separator: ";").dropFirst() {
            let pair = parameter.split(separator: "=", maxSplits: 1).map {
                $0.trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "\"")))
            }
            if pair.count == 2, pair[0].lowercased() == "charset" { return pair[1] }
        }
        return nil
    }

    /// Gmail has undone the transfer encoding; the bytes are in the part's charset. UTF-8 when it names none or
    /// one Foundation doesn't know, and Latin-1 as a last resort, which decodes any bytes.
    private static func decodeText(_ data: Data, charset: String?) -> String {
        if let charset {
            let cfEncoding = CFStringConvertIANACharSetNameToEncoding(charset as CFString)
            if cfEncoding != kCFStringEncodingInvalidId {
                let encoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cfEncoding))
                if let text = String(data: data, encoding: encoding) { return text }
            }
        }
        return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) ?? ""
    }
}

extension GmailLabel {
    var storeLabel: Label {
        Label(id: id, name: name, kind: type == "user" ? .user : .system)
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
