#if DEBUG
import Foundation

/// Debug builds only: odd mails the thread must show without a blank body (FR-27), as Gmail's `messages.get` JSON.
/// `FakeGmailServer`'s `odd-mail` mode serves them as an inbox, one thread each, for the tests and the fake-data
/// mode. Every person in them is made up, on example.com.
///
/// Each is a file in `Mail/OddMail/`, copied into the Debug app only (`project.yml`), except the long mail, which
/// is built here so no 1 MB file is in git. The files' bodies are base64url, as Gmail sends them; each one's
/// subject repeats its note.
enum OddMail {
    struct Fixture: Sendable, Hashable, CustomStringConvertible {
        let number: Int
        /// The file in `Mail/OddMail/`, without `.json`, or nil for the mail built here.
        let file: String?
        /// What is odd about it.
        let note: String

        var messageID: String { String(format: "m-odd-%02d", number) }
        var threadID: String { String(format: "t-odd-%02d", number) }
        var description: String { "\(number): \(note)" }
    }

    static let fixtures: [Fixture] = [
        Fixture(number: 1, file: "odd-mail-01-html-only", note: "one text/html part, no multipart"),
        Fixture(number: 2, file: "odd-mail-02-plain-only", note: "one text/plain part, no multipart"),
        Fixture(number: 3, file: "odd-mail-03-nested-multipart",
                note: "multipart/alternative in multipart/related in multipart/mixed, with an inline image and a PDF"),
        Fixture(number: 4, file: "odd-mail-04-latin-1",
                note: "HTML labelled ISO-8859-1, with Windows-1252 curly quotes and dash"),
        Fixture(number: 5, file: "odd-mail-05-shift-jis", note: "HTML in Shift_JIS, labelled so"),
        Fixture(number: 6, file: "odd-mail-06-wrong-charset", note: "HTML labelled ISO-8859-1 whose bytes are UTF-8"),
        Fixture(number: 7, file: "odd-mail-07-missing-charset",
                note: "HTML in Shift_JIS with no charset in its header, only in its own meta tag"),
        Fixture(number: 8, file: "odd-mail-08-empty-plain-part", note: "an empty text/plain part beside a full HTML part"),
        Fixture(number: 9, file: "odd-mail-09-empty-html-part",
                note: "an HTML part with no content beside a full text/plain part"),
        Fixture(number: 10, file: "odd-mail-10-attachment-only", note: "the whole body is one PDF attachment"),
        Fixture(number: 11, file: "odd-mail-11-calendar-invite",
                note: "a calendar invite: text/calendar beside plain and HTML, and an .ics attachment"),
        Fixture(number: 12, file: "odd-mail-12-forwarded-rfc822",
                note: "a forwarded mail attached as message/rfc822, its parts nested under it"),
        Fixture(number: 13, file: nil, note: "an HTML newsletter of about 1 MB"),
        Fixture(number: 14, file: "odd-mail-14-no-html-tags", note: "HTML with no html, head or body tag"),
        Fixture(number: 15, file: "odd-mail-15-inline-image-only", note: "the only body is an inline image"),
        Fixture(number: 16, file: "odd-mail-16-wide-table", note: "a table 900 pixels wide, wider than the screen"),
    ]

    /// The fixture's `messages.get` JSON.
    static func message(_ fixture: Fixture) throws -> [String: Any] {
        guard let file = fixture.file else { return longMail(fixture) }
        guard let url = Bundle.main.url(forResource: file, withExtension: "json") else {
            throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: file])
        }
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: url))
        guard let message = json as? [String: Any] else { throw CocoaError(.fileReadCorruptFile) }
        return message
    }

    /// The bytes `messages.attachments.get` serves for one of the fixtures' attachments: the fake's logo for an
    /// image, made-up text for anything else.
    static func attachment(_ id: String) -> Data? {
        guard id.hasPrefix("att-odd-") else { return nil }
        return id.hasSuffix("-badge") || id.hasSuffix("-photo")
            ? FakeGmailServer.logo : Data("Made-up attachment \(id).\n".utf8)
    }

    /// Mail 13: a newsletter of about 1 MB of HTML, most of it inline styles as such mail carries, with an element
    /// `last-item` at its end.
    private static func longMail(_ fixture: Fixture) -> [String: Any] {
        let style = "font-family:-apple-system,Helvetica,Arial,sans-serif;font-size:15px;line-height:22px;"
            + "color:#1f2933;padding:6px 12px;border-bottom:1px solid #e4e7eb;mso-line-height-rule:exactly;"
        let padding = String(repeating: "<span style=\"display:none;max-height:0;overflow:hidden\">&#8203;</span>", count: 30)
        let items = (1...420).map { number in
            "<table role=\"presentation\" width=\"100%\" cellpadding=\"0\" cellspacing=\"0\" border=\"0\">"
                + "<tr><td style=\"\(style)\"\(number == 420 ? " id=\"last-item\"" : "")>"
                + "Item \(number): a made-up story from Hollow Lane.\(padding)</td></tr></table>"
        }
        let html = "<!DOCTYPE html><html><head><title>Digest</title></head><body>" + items.joined() + "</body></html>"
        let data = Data(html.utf8)
        let subject = "Odd mail: " + fixture.note
        return [
            "id": fixture.messageID, "threadId": fixture.threadID, "labelIds": ["INBOX"],
            "snippet": "Item 1: a made-up story from Hollow Lane.", "sizeEstimate": data.count, "historyId": "2000",
            "internalDate": "1796130000000",
            "payload": [
                "partId": "", "mimeType": "text/html", "filename": "",
                "headers": [
                    ["name": "From", "value": "Hollow Lane Digest <digest@example.com>"],
                    ["name": "To", "value": "Sam Tester <sam@example.com>"],
                    ["name": "Subject", "value": subject],
                    ["name": "Message-ID", "value": "<\(fixture.messageID)@mail.example.com>"],
                    ["name": "Content-Type", "value": "text/html; charset=UTF-8"],
                ],
                "body": ["size": data.count, "data": base64URL(data)],
            ] as [String: Any],
        ]
    }
}
#endif
