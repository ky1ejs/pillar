import Foundation
import PillarStore

/// Builds the raw RFC 5322 message for an `OutgoingMail`: no UI and no network.
///
/// - Every header value is checked first: a CR, LF or other control character, an address that isn't one plain
///   address, or a malformed message id or type is refused with a `MIMEBuildError` before anything is built, as
///   `gmail-mcp`'s `mime.go` does for the service.
/// - Header lines stay within 78 characters. Non-ASCII subjects and display names are RFC 2047 encoded words
///   (UTF-8, base64), and a display name with specials is a quoted string.
/// - The body is `text/plain; charset=utf-8`: 7bit when it is ASCII with short lines, quoted-printable otherwise, so
///   no line passes 76 characters, well within RFC 5322's 998.
/// - With attachments the message is `multipart/mixed`, each attachment base64 in 76-character lines with an
///   RFC 2231 filename when it needs one, and a boundary checked to appear in no part.
// periphery:ignore - PILLAR-129 (send through Gmail) is the first caller; only the tests build a message until then.
public enum MIMEBuilder {
    /// The longest header line written, CRLF aside (RFC 5322 section 2.1.1's "SHOULD").
    static let maxHeaderLine = 78

    /// - Parameters:
    ///   - date: the `Date` header's time.
    ///   - timeZone: the zone the `Date` header is written in.
    public static func build(_ mail: OutgoingMail, date: Date, timeZone: TimeZone = .current) throws -> BuiltMessage {
        try validate(mail)
        let domain = mail.from.address.split(separator: "@").last.map { $0.lowercased() } ?? ""
        let messageID = "<\(mail.draftID.uuidString.lowercased())@\(domain)>"

        var headers: [String] = []
        headers.append(addressHeader("From", [mail.from]))
        for (name, list) in [("To", mail.to), ("Cc", mail.cc), ("Bcc", mail.bcc)] where !list.isEmpty {
            headers.append(addressHeader(name, list))
        }
        headers.append(subjectHeader(mail.subject))
        headers.append("Date: \(dateFormatter(timeZone).string(from: date))")
        headers.append("Message-ID: \(messageID)")
        if let inReplyTo = mail.inReplyTo {
            headers.append(fold("In-Reply-To", atoms: [inReplyTo.trimmingCharacters(in: .whitespaces)]))
        }
        if !mail.references.isEmpty {
            headers.append(fold("References", atoms: mail.references.map {
                $0.trimmingCharacters(in: .whitespaces)
            }))
        }
        headers.append("MIME-Version: 1.0")

        let text = textPart(mail.body)
        var message: String
        if mail.attachments.isEmpty {
            message = (headers + text.headers).joined(separator: crlf) + crlf + crlf + text.body
        } else {
            let parts = [text] + mail.attachments.map(attachmentPart)
            let boundary = boundary(avoiding: parts)
            headers.append(fold("Content-Type", atoms: ["multipart/mixed;", "boundary=\"\(boundary)\""]))
            message = headers.joined(separator: crlf) + crlf + crlf
            for part in parts {
                // The CRLF after the body belongs to the next delimiter (RFC 2046 section 5.1.1), so the body keeps
                // its own last line break.
                message += "--\(boundary)" + crlf + part.headers.joined(separator: crlf) + crlf + crlf
                message += part.body + crlf
            }
            message += "--\(boundary)--" + crlf
        }
        return BuiltMessage(messageID: messageID, data: Data(message.utf8))
    }

    private static let crlf = "\r\n"

    // MARK: - Checks

    private static func validate(_ mail: OutgoingMail) throws {
        var checks: [(field: String, value: String)] = [("Subject", mail.subject)]
        let addressFields = [("From", [mail.from]), ("To", mail.to), ("Cc", mail.cc), ("Bcc", mail.bcc)]
        for (field, list) in addressFields {
            for address in list {
                checks.append((field, address.name))
                checks.append((field, address.address))
            }
        }
        if let inReplyTo = mail.inReplyTo { checks.append(("In-Reply-To", inReplyTo)) }
        for reference in mail.references { checks.append(("References", reference)) }
        for (index, attachment) in mail.attachments.enumerated() {
            checks.append(("attachment \(index + 1) filename", attachment.filename))
            checks.append(("attachment \(index + 1) type", attachment.mimeType))
        }
        for check in checks where check.value.unicodeScalars.contains(where: isForbiddenControl) {
            throw MIMEBuildError.controlCharacterInHeader(field: check.field)
        }

        for (field, list) in addressFields {
            for address in list where !isValidAddress(address.address) {
                throw MIMEBuildError.invalidAddress(field: field)
            }
        }
        if mail.to.isEmpty && mail.cc.isEmpty && mail.bcc.isEmpty { throw MIMEBuildError.noRecipients }
        if let inReplyTo = mail.inReplyTo, !isValidMessageID(inReplyTo) {
            throw MIMEBuildError.invalidMessageID(field: "In-Reply-To")
        }
        if !mail.references.allSatisfy(isValidMessageID) { throw MIMEBuildError.invalidMessageID(field: "References") }
        for (index, attachment) in mail.attachments.enumerated() where !isValidMIMEType(attachment.mimeType) {
            throw MIMEBuildError.invalidMIMEType(field: "attachment \(index + 1) type")
        }
    }

    /// Every C0 control but tab, and DEL: CR and LF above all, which would end the header line.
    private static func isForbiddenControl(_ scalar: Unicode.Scalar) -> Bool {
        (scalar.value < 0x20 && scalar != "\t") || scalar.value == 0x7F
    }

    /// RFC 5322's `atext`: the characters an unquoted word may hold.
    private static let atext = CharacterSet(charactersIn:
        "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789!#$%&'*+-/=?^_`{|}~")

    private static func isAtext(_ scalar: Unicode.Scalar) -> Bool { atext.contains(scalar) }

    /// One `local@domain`: a dot-atom local part and a domain of two or more letter, digit and hyphen labels. No
    /// quoted local parts, comments, display names or lists, and ASCII only.
    static func isValidAddress(_ address: String) -> Bool {
        guard address.utf8.count <= 254 else { return false }
        let halves = address.split(separator: "@", omittingEmptySubsequences: false)
        guard halves.count == 2, halves[0].utf8.count <= 64 else { return false }
        let localAtoms = halves[0].split(separator: ".", omittingEmptySubsequences: false)
        guard localAtoms.allSatisfy({ !$0.isEmpty && $0.unicodeScalars.allSatisfy(isAtext) }) else { return false }
        let labels = halves[1].split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2 else { return false }
        return labels.allSatisfy { label in
            !label.isEmpty && label.count <= 63 && !label.hasPrefix("-") && !label.hasSuffix("-")
                && label.unicodeScalars.allSatisfy { $0.isASCII && (isAlphanumeric($0) || $0 == "-") }
        }
    }

    private static func isAlphanumeric(_ scalar: Unicode.Scalar) -> Bool {
        CharacterSet.alphanumerics.contains(scalar)
    }

    /// One `<left@right>` with printable ASCII and no spaces inside, as a `Message-ID` header gives it.
    private static func isValidMessageID(_ id: String) -> Bool {
        let trimmed = id.trimmingCharacters(in: .whitespaces)
        guard trimmed.count >= 3, trimmed.hasPrefix("<"), trimmed.hasSuffix(">") else { return false }
        let inner = trimmed.dropFirst().dropLast()
        return !inner.isEmpty && inner.unicodeScalars.allSatisfy {
            $0.value > 0x20 && $0.value < 0x7F && $0 != "<" && $0 != ">"
        }
    }

    /// RFC 2045's `token`: printable ASCII but space and `tspecials`.
    private static func isToken<S: StringProtocol>(_ value: S) -> Bool {
        !value.isEmpty && value.unicodeScalars.allSatisfy {
            $0.value > 0x20 && $0.value < 0x7F && !"()<>@,;:\\\"/[]?=".unicodeScalars.contains($0)
        }
    }

    private static func isValidMIMEType(_ type: String) -> Bool {
        if type.isEmpty { return true }
        let halves = type.split(separator: "/", omittingEmptySubsequences: false)
        return halves.count == 2 && isToken(halves[0]) && isToken(halves[1])
    }

    // MARK: - Headers

    /// Joins the atoms with spaces, starting a new line, indented with a space, wherever the next atom would pass
    /// `maxHeaderLine`. That includes the first atom: one too long to follow `Name:` starts on the next line, as a
    /// long message id or MIME type does. An atom never splits, so an atom longer than a line makes a longer line,
    /// on a line of its own.
    static func fold(_ name: String, atoms: [String]) -> String {
        var lines: [String] = []
        var line = name + ":"
        for atom in atoms {
            if line.count + 1 + atom.count > maxHeaderLine {
                lines.append(line)
                line = ""
            }
            line += " " + atom
        }
        lines.append(line)
        return lines.joined(separator: crlf)
    }

    private static func subjectHeader(_ subject: String) -> String {
        let words = subject.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        let plain = fold("Subject", atoms: words)
        let fitsAsPlain = subject.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value < 0x7F }
            && !subject.contains("=?") && !subject.hasPrefix(" ") && !subject.hasSuffix(" ")
            && !subject.contains("  ")
            && plain.components(separatedBy: crlf).allSatisfy { $0.count <= maxHeaderLine }
        return fitsAsPlain ? plain : fold("Subject", atoms: encodedWords(subject))
    }

    private static func addressHeader(_ name: String, _ addresses: [EmailAddress]) -> String {
        var atoms: [String] = []
        for (index, address) in addresses.enumerated() {
            var mailbox = displayNameAtoms(address.name)
            mailbox.append(mailbox.isEmpty ? address.address : "<\(address.address)>")
            if index < addresses.count - 1 { mailbox[mailbox.count - 1] += "," }
            atoms += mailbox
        }
        return fold(name, atoms: atoms)
    }

    /// A display name as header atoms: its words as they are when they are all `atext`, one quoted string when it
    /// is printable ASCII with specials, and encoded words otherwise or when quoting would make a line too long.
    private static func displayNameAtoms(_ name: String) -> [String] {
        let name = name.trimmingCharacters(in: .whitespaces)
        if name.isEmpty { return [] }
        let printableASCII = name.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value < 0x7F }
        if printableASCII && !name.contains("=?") {
            let words = name.split(separator: " ", omittingEmptySubsequences: false)
            if words.allSatisfy({ !$0.isEmpty && $0.unicodeScalars.allSatisfy(isAtext) }) && name.count <= 60 {
                return words.map(String.init)
            }
            let quoted = "\"" + name.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"") + "\""
            if quoted.count <= 60 { return [quoted] }
        }
        return encodedWords(name)
    }

    /// The text as RFC 2047 encoded words in UTF-8 and base64, each of whole Unicode scalars and at most 39 bytes, so
    /// a word is at most 64 characters and fits on a line after any header name here. A decoder joins adjacent words
    /// and drops the spaces between them, so the text's own spaces are inside the words.
    static func encodedWords(_ text: String) -> [String] {
        var words: [String] = []
        var chunk = Data()
        func flush() {
            guard !chunk.isEmpty else { return }
            words.append("=?UTF-8?B?\(chunk.base64EncodedString())?=")
            chunk.removeAll()
        }
        for scalar in text.unicodeScalars {
            let bytes = Data(String(scalar).utf8)
            if chunk.count + bytes.count > 39 { flush() }
            chunk.append(bytes)
        }
        flush()
        return words
    }

    private static func dateFormatter(_ timeZone: TimeZone) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
        return formatter
    }

    // MARK: - Parts

    struct Part {
        var headers: [String]
        /// The encoded body, ending in CRLF.
        var body: String
    }

    private static func textPart(_ text: String) -> Part {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
        let isSevenBit = lines.allSatisfy { line in
            line.utf8.count <= 76
                && line.unicodeScalars.allSatisfy { ($0.value >= 0x20 && $0.value < 0x7F) || $0 == "\t" }
        }
        let body = isSevenBit ? lines.joined(separator: crlf) : lines.map(quotedPrintable).joined(separator: crlf)
        return Part(
            headers: [
                "Content-Type: text/plain; charset=utf-8",
                "Content-Transfer-Encoding: \(isSevenBit ? "7bit" : "quoted-printable")",
            ],
            body: body + crlf
        )
    }

    /// One line of text in quoted-printable (RFC 2045 section 6.7), broken with soft line breaks so no line passes 76
    /// characters. A space or tab at the end of the line is encoded, since transports may strip it.
    static func quotedPrintable(_ line: String) -> String {
        let bytes = Array(line.utf8)
        var output = ""
        var current = 0
        for (index, byte) in bytes.enumerated() {
            let isLast = index == bytes.count - 1
            let literal = (byte >= 33 && byte <= 126 && byte != UInt8(ascii: "="))
                || ((byte == UInt8(ascii: " ") || byte == UInt8(ascii: "\t")) && !isLast)
            let token = literal ? String(UnicodeScalar(byte)) : String(format: "=%02X", byte)
            // Room for the token and, unless it ends the line, a soft break's "=".
            let room = isLast ? 76 : 75
            if current + token.count > room {
                output += "=" + crlf
                current = 0
            }
            output += token
            current += token.count
        }
        return output
    }

    private static func attachmentPart(_ attachment: OutgoingAttachment) -> Part {
        // RFC 2046 allows only 7bit, 8bit or binary for message/* and multipart/* (sections 5.1 and 5.2), so those
        // go out as opaque bytes, keeping every attachment base64.
        let declared = attachment.mimeType.lowercased()
        let opaque = declared.isEmpty || declared.hasPrefix("message/") || declared.hasPrefix("multipart/")
        let type = opaque ? "application/octet-stream" : declared
        let filename = attachment.filename.isEmpty ? "attachment" : attachment.filename
        let encoded = attachment.data.base64EncodedString(
            options: [.lineLength76Characters, .endLineWithCarriageReturn, .endLineWithLineFeed]
        )
        return Part(
            headers: [
                fold("Content-Type", atoms: ["\(type);"] + parameter("name", filename)),
                fold("Content-Disposition", atoms: ["attachment;"] + parameter("filename", filename)),
                "Content-Transfer-Encoding: base64",
            ],
            body: encoded.isEmpty ? "" : encoded + crlf
        )
    }

    /// A filename parameter as header atoms: a quoted string when the name is printable ASCII without quotes or
    /// backslashes and short, and RFC 2231 percent-encoded UTF-8 otherwise, in numbered sections of at most 50
    /// characters when it is long. A section never splits a character.
    static func parameter(_ name: String, _ value: String) -> [String] {
        let plain = value.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value < 0x7F && $0 != "\"" && $0 != "\\" }
        if plain && value.count <= 50 { return ["\(name)=\"\(value)\""] }

        let attributeChars = CharacterSet(charactersIn:
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789!#$&+-.^_`|~")
        var sections: [String] = []
        var section = ""
        for scalar in value.unicodeScalars {
            let encoded = attributeChars.contains(scalar)
                ? String(scalar)
                : String(scalar).utf8.map { String(format: "%%%02X", $0) }.joined()
            if section.count + encoded.count > 50 {
                sections.append(section)
                section = ""
            }
            section += encoded
        }
        sections.append(section)

        if sections.count == 1 { return ["\(name)*=utf-8''\(sections[0])"] }
        return sections.enumerated().map { index, section in
            let prefix = index == 0 ? "utf-8''" : ""
            let separator = index < sections.count - 1 ? ";" : ""
            return "\(name)*\(index)*=\(prefix)\(section)\(separator)"
        }
    }

    /// A boundary that appears in no part. Base64 and quoted-printable output can't hold `=_`, so the first try
    /// holds; the check is there in case that changes.
    private static func boundary(avoiding parts: [Part]) -> String {
        while true {
            let candidate = "=_pillar_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            let inAPart = parts.contains { part in
                part.body.contains(candidate) || part.headers.contains { $0.contains(candidate) }
            }
            if !inAPart { return candidate }
        }
    }
}
