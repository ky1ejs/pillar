#if DEBUG
import Foundation

/// Debug builds only: odd mails the thread must show without a blank body (FR-27), as Gmail's `messages.get` JSON.
/// `FakeGmailServer`'s `odd-mail` mode serves them as an inbox, one thread each, for the tests and the fake-data
/// mode. Every person in them is made up, on example.com.
///
/// Each is a file in `Mail/OddMail/`, copied into the Debug app only (`project.yml`), except the long mail, which
/// is built here so no 1 MB file is in git, and mails 17 to 21, built here so their markup and text read as they
/// are. The files' bodies are base64url, as Gmail sends them; each one's subject repeats its note.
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
        Fixture(number: 17, file: nil,
                note: "a notification laid out in tables, styled from its head, with a comment before its doctype"),
        Fixture(number: 18, file: nil, note: "plain HTML with links, and no font, colour or style of its own"),
        Fixture(number: 19, file: nil,
                note: "a newsletter made for the device's width, in a box 650 pixels wide, with rules for wide screens"),
        Fixture(number: 20, file: nil, note: "one text/plain part with web addresses and an email address in it"),
        Fixture(number: 21, file: nil, note: "a text/plain part of about 20 KB with a web address in it"),
    ]

    /// The fixture's `messages.get` JSON.
    static func message(_ fixture: Fixture) throws -> [String: Any] {
        guard let file = fixture.file else {
            switch fixture.number {
            case 17: return built(fixture, html: notification, from: "Example Builds <builds@example.com>",
                                  date: "1796148000000", image: notificationImage)
            case 18: return built(fixture, html: plainNotification, from: "Ada Fernsby <notify@example.com>",
                                  date: "1796155200000")
            case 19: return built(fixture, html: responsiveNewsletter, from: "Hollow Lane News <news@example.com>",
                                  date: "1796158800000")
            case 20: return built(fixture, plain: plainWithLinks, from: "Example Tasks <tasks@example.com>",
                                  date: "1796162400000")
            case 21: return built(fixture, plain: longPlain, from: "Example Tasks <tasks@example.com>",
                                  date: "1796166000000")
            default: return longMail(fixture)
            }
        }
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

    /// Mail 17's banner: a `cid:` image, declared 560 by 168 (the fake's logo's shape), so its box can be held at
    /// that shape, scaled to the cell, before it loads.
    static let notificationImage = "badge.odd-17@example.com"

    /// Mail 17: shaped like a typical notification mail. A centred table layout no wider than 600 pixels, styled by
    /// a `<style>` block in its head: padding on the content cell, margins on the heading and the paragraphs, a
    /// banner with a declared width and height. Its footer's paragraphs keep WebKit's own margins. A comment comes
    /// before its doctype, as a mail template leaves one, which HTML's parser allows: the mail is in standards mode.
    static let notification = """
        <!-- Made-up notification template, version 3 -->
        <!DOCTYPE html>
        <html lang="en"><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>Build 12 is ready</title>
        <style>
        body { margin: 0; padding: 0; background: #f2f2f5; }
        .content { padding: 24px 28px; background: #ffffff; }
        .content h1 { margin: 20px 0 12px; font: bold 22px/28px Helvetica, Arial, sans-serif; color: #1d1d1f; }
        .content p { margin: 0 0 14px; font: 15px/22px Helvetica, Arial, sans-serif; color: #1d1d1f; }
        .footer { padding: 4px 28px 24px; font: 12px/16px Helvetica, Arial, sans-serif; color: #6e6e73; }
        </style></head>
        <body>
        <table role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0"><tr><td align="center">
        <table role="presentation" width="100%" style="max-width:600px" cellpadding="0" cellspacing="0" border="0">
        <tr><td class="content" id="content">
        <img id="banner" src="cid:\(notificationImage)" width="560" height="168" alt="Example Builds">
        <h1 id="heading">Build 12 of Hollow Lane is ready to test</h1>
        <p id="first">Build 12 of the Hollow Lane app is ready for you to install and test.</p>
        <p id="second">Open the Example Builds app on your phone to install it. It stays available for 90 days.</p>
        <p id="third">Thanks for testing, the Hollow Lane team</p>
        </td></tr>
        <tr><td class="footer">
        <p id="footer-first">You're getting this because you test Hollow Lane builds.</p>
        <p id="footer-second">Example Builds, 1 Example Way, Exampletown</p>
        </td></tr></table>
        </td></tr></table>
        </body></html>
        """

    /// Mail 18: shaped like a code host's notification mail. Plain HTML with no doctype, no font, no colour and no
    /// style block, a few links, and one link its sender coloured.
    static let plainNotification = """
        <p id="first">Ada Fernsby commented on issue 7, "The map tiles load slowly".</p>
        <p id="second">I see it on the first load only. After that the tiles come from the cache.</p>
        <p style="font-size:small;color:#666666">&mdash;<br>
        <a id="link" href="https://code.example.com/hollow-lane/app/issues/7">View it on Example Code</a>, or
        <a id="coloured" style="color:#666666" href="https://code.example.com/settings/notifications">unsubscribe</a>.
        </p>
        """

    /// Mail 19: shaped like the newsletter in PILLAR-251. Its viewport asks for the device's width, but one outer box
    /// is 650 pixels wide, and rules for screens of 525 pixels or more widen the margins.
    static let responsiveNewsletter = """
        <!doctype html>
        <html lang="en"><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>Weekend reads</title>
        <style>
        body { margin: 0; background: #e5e5ea; }
        .column { max-width: 650px; margin: 0 auto; background: #ffffff; }
        .inset { margin: 0 25px; }
        .inset h1 { margin: 0; padding: 28px 0 8px; font: bold 30px/30px Helvetica, Arial, sans-serif; }
        .inset p { margin: 0; padding: 0 0 12px; font: 15px/20px Helvetica, Arial, sans-serif; color: #666666; }
        .picture { padding-bottom: 75%; margin: 0 0 10px; background: #3b6ea5; }
        @media only screen and (min-width: 525px) { .inset { margin: 0 75px !important; } }
        </style></head>
        <body>
        <div id="outer" style="box-sizing:border-box;margin:0 auto;max-width:none;width:650px">
        <div class="column"><div class="inset" id="inset">
        <h1 id="heading">Good morning from Hollow Lane</h1>
        <p>Here's what to read this weekend.</p>
        <div class="picture"></div>
        <p id="story">The bakery on Elm Street has a new oven, and the garden club has too many tulips.</p>
        </div></div></div>
        </body></html>
        """

    /// Mail 20: shaped like the notification in PILLAR-252, with no HTML part.
    static let plainWithLinks = """
        This task waits on your answer:

        HOLLOW-7  Should the map show footpaths?
        https://tasks.example.com/hollow-lane/HOLLOW-7

        Questions? Write to tasks@example.com.
        """

    /// Mail 21: long enough that its links are looked for off the main thread (`PlainMailText`).
    static let longPlain = "All of this week's notes: https://tasks.example.com/hollow-lane/notes\n\n"
        + String(repeating: "A made-up note from Hollow Lane.\n", count: 600)

    /// A fixture built here with one text/plain part.
    private static func built(_ fixture: Fixture, plain: String, from: String, date: String) -> [String: Any] {
        let data = Data(plain.utf8)
        return [
            "id": fixture.messageID, "threadId": fixture.threadID, "labelIds": ["INBOX"],
            "snippet": fixture.note, "sizeEstimate": data.count, "historyId": "2000", "internalDate": date,
            "payload": [
                "partId": "", "mimeType": "text/plain", "filename": "",
                "headers": [
                    ["name": "From", "value": from],
                    ["name": "To", "value": "Sam Tester <sam@example.com>"],
                    ["name": "Subject", "value": "Odd mail: " + fixture.note],
                    ["name": "Message-ID", "value": "<\(fixture.messageID)@mail.example.com>"],
                    ["name": "Content-Type", "value": "text/plain; charset=UTF-8"],
                ],
                "body": ["size": data.count, "data": base64URL(data)],
            ] as [String: Any],
        ]
    }

    /// A fixture built here: `html` as its one HTML part, and with `image`, a `cid:` image part beside it, as
    /// multipart/related. The image's bytes are the fake's logo (`attachment(_:)`).
    private static func built(_ fixture: Fixture, html: String, from: String, date: String, image: String? = nil)
        -> [String: Any] {
        let data = Data(html.utf8)
        let subject = "Odd mail: " + fixture.note
        let text: [String: Any] = [
            "partId": image == nil ? "" : "0", "mimeType": "text/html", "filename": "",
            "headers": [["name": "Content-Type", "value": "text/html; charset=UTF-8"]],
            "body": ["size": data.count, "data": base64URL(data)],
        ]
        var headers = [
            ["name": "From", "value": from],
            ["name": "To", "value": "Sam Tester <sam@example.com>"],
            ["name": "Subject", "value": subject],
            ["name": "Message-ID", "value": "<\(fixture.messageID)@mail.example.com>"],
        ]
        var payload = text
        if let image {
            headers.append(["name": "Content-Type", "value": "multipart/related; boundary=\"rel-\(fixture.number)\""])
            payload = [
                "partId": "", "mimeType": "multipart/related", "filename": "", "headers": headers,
                "body": ["size": 0],
                "parts": [text, [
                    "partId": "1", "mimeType": "image/png", "filename": "badge.png",
                    "headers": [
                        ["name": "Content-Type", "value": "image/png; name=\"badge.png\""],
                        ["name": "Content-Disposition", "value": "inline; filename=\"badge.png\""],
                        ["name": "Content-ID", "value": "<\(image)>"],
                    ],
                    "body": ["size": FakeGmailServer.logo.count, "attachmentId": "att-odd-\(fixture.number)-badge"],
                ] as [String: Any]],
            ]
        } else {
            payload["headers"] = headers + [["name": "Content-Type", "value": "text/html; charset=UTF-8"]]
        }
        return [
            "id": fixture.messageID, "threadId": fixture.threadID, "labelIds": ["INBOX"],
            "snippet": fixture.note, "sizeEstimate": data.count, "historyId": "2000", "internalDate": date,
            "payload": payload,
        ]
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
