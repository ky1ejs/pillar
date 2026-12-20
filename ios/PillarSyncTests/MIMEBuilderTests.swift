import Foundation
import PillarStore
import Testing
@testable import PillarSync

// The outgoing-mail builder (PILLAR-128, part of FR-24). The round-trip tests build a mail and read it back with
// `ParsedEntity` (MIMEParser.swift) to the same headers, text and attachment bytes. Every person is made up, on
// example.com.

@Suite struct MIMEBuilderTests {
    static let ada = EmailAddress(name: "Ada Fernsby", address: "ada@example.com")
    static let bruno = EmailAddress(name: "Bruno Quill", address: "bruno@example.com")
    static let cleo = EmailAddress(address: "cleo@example.com")
    static let dev = EmailAddress(name: "Dev Oakes", address: "dev@example.com")
    /// 2026-12-19 14:30:05 UTC.
    static let date = Date(timeIntervalSince1970: 1_797_690_605)
    static let utc = TimeZone(identifier: "UTC")!

    static func mail(
        subject: String = "Lunch on Friday",
        body: String = "Are you free at noon?\nThe usual place.",
        from: EmailAddress = ada,
        to: [EmailAddress] = [bruno],
        cc: [EmailAddress] = [],
        bcc: [EmailAddress] = [],
        attachments: [OutgoingAttachment] = [],
        inReplyTo: String? = nil,
        references: [String] = [],
        draftID: UUID = UUID(uuidString: "6F1C2B8A-1D2E-4F3A-9B4C-5D6E7F8A9B0C")!
    ) -> OutgoingMail {
        OutgoingMail(
            draftID: draftID, from: from, to: to, cc: cc, bcc: bcc, subject: subject, body: body,
            attachments: attachments, inReplyTo: inReplyTo, references: references
        )
    }

    static func build(_ mail: OutgoingMail) throws -> (BuiltMessage, ParsedEntity) {
        let built = try MIMEBuilder.build(mail, date: date, timeZone: utc)
        return (built, try ParsedEntity(built.data))
    }

    /// The decoded text of a text part, line endings back to `\n`, without the CRLF the builder ends it with.
    static func text(of entity: ParsedEntity) throws -> String {
        let decoded = String(data: try entity.decodedBody(), encoding: .utf8) ?? ""
        #expect(decoded.hasSuffix("\r\n"))
        // Swift reads CRLF as one Character, so this drops the whole line break.
        return String(decoded.dropLast()).replacingOccurrences(of: "\r\n", with: "\n")
    }

    static func expectLineLimits(_ entity: ParsedEntity) {
        for line in entity.headerLines { #expect(line.count <= 78, "header line too long: \(line)") }
        for line in entity.allLines { #expect(line.utf8.count <= 998) }
    }

    // MARK: - Round trips (FR-24)

    @Test func fr24PlainMailRoundTrips() throws {
        let (built, parsed) = try Self.build(Self.mail(cc: [Self.cleo], bcc: [Self.dev]))

        #expect(try parsed.addresses("From") == [Self.ada])
        #expect(try parsed.addresses("To") == [Self.bruno])
        #expect(try parsed.addresses("Cc") == [Self.cleo])
        #expect(try parsed.addresses("Bcc") == [Self.dev])
        #expect(try parsed.decodedHeader("Subject") == "Lunch on Friday")
        #expect(try parsed.header("Date") == "Sat, 19 Dec 2026 14:30:05 +0000")
        #expect(try parsed.header("MIME-Version") == "1.0")
        #expect(try parsed.header("Message-ID") == "<6f1c2b8a-1d2e-4f3a-9b4c-5d6e7f8a9b0c@example.com>")
        #expect(try parsed.header("Message-ID") == built.messageID)
        #expect(try parsed.header("In-Reply-To") == nil)
        #expect(try parsed.header("References") == nil)
        #expect(try parsed.contentType().type == "text/plain")
        #expect(try parsed.contentType().parameters["charset"] == "utf-8")
        #expect(try parsed.header("Content-Transfer-Encoding") == "7bit")
        #expect(try Self.text(of: parsed) == "Are you free at noon?\nThe usual place.")
        Self.expectLineLimits(parsed)

        // The base64url form is the same bytes, in the URL-safe alphabet with no padding.
        #expect(Data(base64URLEncoded: built.base64URL) == built.data)
        #expect(!built.base64URL.contains { "+/=".contains($0) })
    }

    @Test func fr24ReplyRoundTripsWithThreadingHeaders() throws {
        let original = "<CAF1x9@mail.example.com>"
        let earlier = ["<root.1@example.com>", "<second.2@example.com>"]
        let reply = Self.mail(
            subject: "Re: Lunch on Friday",
            body: "Noon works.\n\nOn Friday, Bruno wrote:\n> Are you free at noon?",
            to: [Self.bruno],
            inReplyTo: original,
            references: earlier + [original]
        )
        let (_, parsed) = try Self.build(reply)

        #expect(try parsed.header("In-Reply-To") == original)
        let references = try #require(try parsed.header("References"))
        #expect(references.split(whereSeparator: \.isWhitespace).map(String.init) == earlier + [original])
        #expect(try parsed.decodedHeader("Subject") == "Re: Lunch on Friday")
        #expect(try parsed.addresses("To") == [Self.bruno])
        #expect(try Self.text(of: parsed) == "Noon works.\n\nOn Friday, Bruno wrote:\n> Are you free at noon?")
        Self.expectLineLimits(parsed)
    }

    @Test func fr24MailWithTwoAttachmentsRoundTripsByteForByte() throws {
        let pdf = Data((0..<3000).map { UInt8(($0 * 7 + 3) % 256) })
        let image = Data((0...255).map(UInt8.init) + (0...255).reversed().map(UInt8.init))
        let attachments = [
            OutgoingAttachment(filename: "agenda.pdf", mimeType: "application/pdf", data: pdf),
            OutgoingAttachment(filename: "Café menu 菜单.png", mimeType: "image/png", data: image),
        ]
        let (_, parsed) = try Self.build(Self.mail(body: "Two files attached.", attachments: attachments))

        let contentType = try parsed.contentType()
        #expect(contentType.type == "multipart/mixed")
        let boundary = try #require(contentType.parameters["boundary"])
        let parts = try parsed.parts()
        #expect(parts.count == 3)

        #expect(try parts[0].contentType().type == "text/plain")
        #expect(try Self.text(of: parts[0]) == "Two files attached.")

        for (part, attachment) in zip(parts.dropFirst(), attachments) {
            #expect(try part.contentType().type == attachment.mimeType)
            #expect(try part.contentType().parameters["name"] == attachment.filename)
            let disposition = try MIMEDecoding.parameterized(try #require(try part.header("Content-Disposition")))
            #expect(disposition.type == "attachment")
            #expect(disposition.parameters["filename"] == attachment.filename)
            #expect(try part.header("Content-Transfer-Encoding") == "base64")
            #expect(try part.decodedBody() == attachment.data)
            // Base64 in lines of 76, the last one shorter.
            let lines = part.rawBody.components(separatedBy: "\r\n").filter { !$0.isEmpty }
            #expect(lines.dropLast().allSatisfy { $0.count == 76 })
            #expect(lines.last!.count <= 76)
        }

        // The boundary appears nowhere but in its delimiter lines.
        for part in parts {
            #expect(!part.rawBody.contains(boundary))
            #expect(!part.headerLines.contains { $0.contains(boundary) })
        }
        Self.expectLineLimits(parsed)
    }

    /// RFC 2046 forbids base64 for message/* and multipart/*, so an attached .eml goes out as opaque bytes
    /// (review of PR 101).
    @Test func fr24MessageAndMultipartAttachmentsGoOutAsOctetStream() throws {
        let eml = Data("Subject: x\r\n\r\nhi\r\n".utf8)
        let attachments = [
            OutgoingAttachment(filename: "fwd.eml", mimeType: "message/rfc822", data: eml),
            OutgoingAttachment(filename: "parts.bin", mimeType: "Multipart/Mixed", data: eml),
        ]
        let (_, parsed) = try Self.build(Self.mail(attachments: attachments))
        for (part, attachment) in zip(try parsed.parts().dropFirst(), attachments) {
            #expect(try part.contentType().type == "application/octet-stream")
            #expect(try part.contentType().parameters["name"] == attachment.filename)
            #expect(try part.header("Content-Transfer-Encoding") == "base64")
            #expect(try part.decodedBody() == eml)
        }
    }

    @Test func fr24LongNonASCIIFilenameUsesRFC2231Sections() throws {
        let filename = "Réunion trimestrielle — 会議の議事録と予算の見直し 2026 🎉 final version.pdf"
        let attachment = OutgoingAttachment(filename: filename, mimeType: "application/pdf", data: Data("%PDF".utf8))
        let (_, parsed) = try Self.build(Self.mail(attachments: [attachment]))
        let part = try parsed.parts()[1]

        let disposition = try #require(try part.header("Content-Disposition"))
        #expect(disposition.contains("filename*0*=utf-8''"))
        #expect(try MIMEDecoding.parameterized(disposition).parameters["filename"] == filename)
        #expect(try part.contentType().parameters["name"] == filename)
        #expect(try part.decodedBody() == Data("%PDF".utf8))
        Self.expectLineLimits(part)
    }

    /// Real message ids and Office MIME types are too long to follow their header's name on one line, so they start
    /// on a continuation line (review of PR 101). An id longer than any line gets a line of its own.
    @Test func fr24LongMessageIDsAndMIMETypesStartOnAContinuationLine() throws {
        let gmail = "<CAF1x9Yq2hZr8Kd3pL0mN7vB4sT6wE9uI1oP5aS3dF8gH2jK4lQ@mail.gmail.com>"
        let outlook = "<AM0PR04MB7123ABCDEF0123456789@AM0PR04MB7123.eurprd04.prod.outlook.com>"
        let docx = "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
        let attachment = OutgoingAttachment(filename: "notes.docx", mimeType: docx, data: Data("PK".utf8))
        let reply = Self.mail(
            subject: "Re: Lunch on Friday", attachments: [attachment], inReplyTo: gmail, references: [outlook, gmail]
        )
        let (_, parsed) = try Self.build(reply)

        #expect(try parsed.header("In-Reply-To") == gmail)
        let references = try #require(try parsed.header("References"))
        #expect(references.split(whereSeparator: \.isWhitespace).map(String.init) == [outlook, gmail])
        #expect(parsed.headerLines.contains("In-Reply-To:"))
        #expect(parsed.headerLines.contains(" " + gmail))
        Self.expectLineLimits(parsed)

        let part = try parsed.parts()[1]
        #expect(try part.contentType().type == docx)
        #expect(try part.contentType().parameters["name"] == "notes.docx")
        #expect(try part.decodedBody() == Data("PK".utf8))
        Self.expectLineLimits(part)

        // Longer than a line even on its own: it stands alone on a continuation line, as short as it can be.
        let tooLong = "<AM0PR04MB7123ABCDEF0123456789ABCDEF0123456@AM0PR04MB7123.eurprd04.prod.outlook.com>"
        let (_, long) = try Self.build(Self.mail(inReplyTo: tooLong, references: [tooLong]))
        #expect(try long.header("In-Reply-To") == tooLong)
        #expect(long.headerLines.contains("In-Reply-To:"))
        #expect(long.headerLines.contains("References:"))
        #expect(long.headerLines.filter { $0.count > 78 } == [" " + tooLong, " " + tooLong])
    }

    // MARK: - Message-ID

    @Test func messageIDIsStablePerDraftUniqueAcrossDraftsAndOnTheFromDomain() throws {
        let first = UUID()
        let again = try MIMEBuilder.build(Self.mail(draftID: first), date: Self.date)
        let later = try MIMEBuilder.build(
            Self.mail(body: "Edited", draftID: first), date: Self.date.addingTimeInterval(60)
        )
        let other = try MIMEBuilder.build(Self.mail(draftID: UUID()), date: Self.date)
        #expect(again.messageID == later.messageID)
        #expect(again.messageID != other.messageID)

        let alias = EmailAddress(name: "Ada", address: "ada@Mail.Example.COM")
        let fromAlias = try MIMEBuilder.build(Self.mail(from: alias, draftID: first), date: Self.date)
        #expect(fromAlias.messageID == "<\(first.uuidString.lowercased())@mail.example.com>")
    }

    // MARK: - Refusals

    @Test(arguments: [
        ("Subject", MIMEBuilderTests.mail(subject: "Hello\r\nBcc: eve@example.com")),
        ("Subject", MIMEBuilderTests.mail(subject: "Hello\nX-Injected: 1")),
        ("Subject", MIMEBuilderTests.mail(subject: "Hello\rthere")),
        ("To", MIMEBuilderTests.mail(to: [
            EmailAddress(name: "Bruno\r\nBcc: eve@example.com", address: "bruno@example.com"),
        ])),
        ("From", MIMEBuilderTests.mail(from: EmailAddress(name: "Ada\n", address: "ada@example.com"))),
        ("Cc", MIMEBuilderTests.mail(cc: [EmailAddress(address: "cleo@example.com\r\nBcc: eve@example.com")])),
        ("In-Reply-To", MIMEBuilderTests.mail(inReplyTo: "<a@example.com>\r\nBcc: eve@example.com")),
        ("References", MIMEBuilderTests.mail(references: ["<a@example.com>\nX: 1"])),
        ("attachment 1 filename", MIMEBuilderTests.mail(attachments: [
            OutgoingAttachment(filename: "a.txt\r\nContent-Type: text/html", mimeType: "text/plain", data: Data()),
        ])),
    ])
    func refusesLineBreaksInAnyHeaderValue(field: String, mail: OutgoingMail) {
        #expect(throws: MIMEBuildError.controlCharacterInHeader(field: field)) {
            try MIMEBuilder.build(mail, date: Self.date)
        }
    }

    @Test(arguments: [
        "bruno@example.com, eve@example.com",
        "Bruno <bruno@example.com>",
        "bruno",
        "bruno@",
        "@example.com",
        "bruno@@example.com",
        "bruno@eve@example.com",
        "bru no@example.com",
        "bruno@example",
        "bruno..q@example.com",
        ".bruno@example.com",
        "bruno@-example.com",
        "brunö@example.com",
        "",
    ])
    func refusesAnythingButOneAddress(address: String) {
        #expect(throws: MIMEBuildError.invalidAddress(field: "To")) {
            try MIMEBuilder.build(Self.mail(to: [EmailAddress(address: address)]), date: Self.date)
        }
    }

    @Test func acceptsPlainAddressesWithAtextAndSubdomains() throws {
        let to = [
            EmailAddress(address: "bruno.quill+mail@sub.example.com"),
            EmailAddress(address: "o'neil_x-y@example.com"),
        ]
        let (_, parsed) = try Self.build(Self.mail(to: to))
        #expect(try parsed.addresses("To") == to)
    }

    @Test func refusesAMailWithNoRecipients() {
        #expect(throws: MIMEBuildError.noRecipients) {
            try MIMEBuilder.build(Self.mail(to: []), date: Self.date)
        }
    }

    @Test func refusesBadMessageIDsAndTypes() {
        #expect(throws: MIMEBuildError.invalidMessageID(field: "In-Reply-To")) {
            try MIMEBuilder.build(Self.mail(inReplyTo: "no-brackets@example.com"), date: Self.date)
        }
        #expect(throws: MIMEBuildError.invalidMessageID(field: "References")) {
            try MIMEBuilder.build(Self.mail(references: ["<a@example.com> <b@example.com>"]), date: Self.date)
        }
        let attachment = OutgoingAttachment(filename: "a", mimeType: "text/plain; charset=x", data: Data())
        #expect(throws: MIMEBuildError.invalidMIMEType(field: "attachment 1 type")) {
            try MIMEBuilder.build(Self.mail(attachments: [attachment]), date: Self.date)
        }
    }

    // MARK: - Encoded words and folding

    @Test(arguments: [
        "Réunion à 15 h : café et croissants ?",
        "会議の議題について",
        "🎉 Launch day 🚀 is here",
        "Señor Müller's naïve façade — résumé",
        String(repeating: "A long subject that keeps going ", count: 8) + "and ends.",
        String(repeating: "Très long sujet avec des accents é è à ", count: 6),
        String(repeating: "x", count: 120),
        "=?UTF-8?B?looks encoded?= but isn't",
        "  spaced  out  ",
    ])
    func subjectsRoundTripWithinLineLimits(subject: String) throws {
        let (_, parsed) = try Self.build(Self.mail(subject: subject))
        #expect(try parsed.decodedHeader("Subject") == subject)
        Self.expectLineLimits(parsed)
    }

    @Test func nonASCIISubjectIsEncodedWordsAndASCIIStaysReadable() throws {
        let (_, accented) = try Self.build(Self.mail(subject: "Café"))
        #expect(try accented.header("Subject")?.hasPrefix("=?UTF-8?B?") == true)
        let (_, plain) = try Self.build(Self.mail(subject: "Lunch on Friday"))
        #expect(plain.headerLines.contains("Subject: Lunch on Friday"))
    }

    @Test(arguments: [
        EmailAddress(name: "Zoë Ångström", address: "zoe@example.com"),
        EmailAddress(name: "山田 太郎", address: "taro@example.com"),
        EmailAddress(name: "Party 🎉 Planner", address: "party@example.com"),
        EmailAddress(name: "Fernsby, Ada (QA)", address: "ada@example.com"),
        EmailAddress(name: "Bruno \"The Quill\" Q.", address: "bruno@example.com"),
        EmailAddress(name: "Back\\slash", address: "slash@example.com"),
        EmailAddress(name: String(repeating: "Very Long Display Name ", count: 5) + "End", address: "long@example.com"),
        EmailAddress(name: String(repeating: "Nom très long, ", count: 6) + "fin", address: "nom@example.com"),
    ])
    func displayNamesRoundTripWithinLineLimits(address: EmailAddress) throws {
        let (_, parsed) = try Self.build(Self.mail(from: address, to: [address, Self.bruno]))
        #expect(try parsed.addresses("From") == [address])
        #expect(try parsed.addresses("To") == [address, Self.bruno])
        Self.expectLineLimits(parsed)
    }

    @Test func displayNameWithSpecialsIsQuoted() throws {
        let from = EmailAddress(name: "Fernsby, Ada", address: "ada@example.com")
        let (_, parsed) = try Self.build(Self.mail(from: from))
        #expect(parsed.headerLines.contains("From: \"Fernsby, Ada\" <ada@example.com>"))
    }

    @Test func manyRecipientsFoldAcrossLines() throws {
        let to = (1...12).map { EmailAddress(name: "Person \($0)", address: "person\($0)@example.com") }
        let (_, parsed) = try Self.build(Self.mail(to: to))
        #expect(try parsed.addresses("To") == to)
        #expect(parsed.headerLines.count(where: { $0.hasPrefix(" ") }) > 1)
        Self.expectLineLimits(parsed)
    }

    // MARK: - Body

    @Test func longAndNonASCIIBodiesAreQuotedPrintableWithin76Characters() throws {
        let body = [
            String(repeating: "word ", count: 1200),
            "Grüße aus Köln — 你好 🌍",
            "trailing space ",
            "tab\tinside and = sign",
            "",
            String(repeating: "é", count: 500),
        ].joined(separator: "\n")
        let (_, parsed) = try Self.build(Self.mail(body: body))
        #expect(try parsed.header("Content-Transfer-Encoding") == "quoted-printable")
        #expect(try Self.text(of: parsed) == body)
        for line in parsed.rawBody.components(separatedBy: "\r\n") { #expect(line.count <= 76) }
        Self.expectLineLimits(parsed)
    }

    @Test func everyLineEndingBecomesCRLF() throws {
        let (_, parsed) = try Self.build(Self.mail(body: "one\r\ntwo\rthree\nfour"))
        #expect(try Self.text(of: parsed) == "one\ntwo\nthree\nfour")
    }
}
