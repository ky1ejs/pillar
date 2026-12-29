import Foundation
import PillarStore
import Testing
@testable import PillarSync

/// FR-27 (PILLAR-125): which parts a message lists as attachments, and what each row shows.
@Suite(.timeLimit(.minutes(10)))
struct AttachmentRowTests {
    private func part(
        _ id: String, _ type: String, filename: String? = nil, text: String? = nil, attachmentID: String? = nil,
        size: Int = 10, contentID: String? = nil, inlineData: Data? = nil
    ) -> MessagePart {
        MessagePart(partID: id, mimeType: type, filename: filename, text: text, attachmentID: attachmentID,
                    size: size, contentID: contentID, inlineData: inlineData)
    }

    /// FR-27: a message's inline image, shown in the body by `cid:`, isn't listed; its PDF attachment is, with its
    /// filename, size and an icon for its type.
    @Test func anInlineImageIsLeftOutAndAnAttachmentListed() {
        let parts = [
            part("1", "text/html", text: "<p>Hello</p><img src='cid:logo.1@mail.example.com' alt=''>"),
            part("2", "image/png", filename: "logo.png", attachmentID: "att-2", contentID: "logo.1@mail.example.com"),
            part("3", "application/pdf", filename: "agenda.pdf", attachmentID: "att-3", size: 9),
        ]
        let rows = AttachmentRow.rows(messageID: "m-inline", parts: parts)
        #expect(rows.map(\.partID) == ["3"])
        let row = rows[0]
        #expect(row.filename == "agenda.pdf")
        #expect(row.sizeText == ByteCountFormatter.string(fromByteCount: 9, countStyle: .file))
        #expect(row.systemImage == "doc.richtext")
    }

    /// FR-27: a message with no attachments lists none: body text, plain or HTML, is never a row.
    @Test func aMessageWithNoAttachmentsListsNone() {
        let parts = [part("0", "text/plain", text: "Hello"), part("1", "text/html", text: "<p>Hello</p>")]
        #expect(AttachmentRow.rows(messageID: "m1", parts: parts).isEmpty)
        #expect(AttachmentRow.rows(messageID: "m1", parts: []).isEmpty)
        let kept = part("0", "text/plain", text: "Hello", inlineData: Data("Hello".utf8))
        #expect(AttachmentRow.rows(messageID: "m1", parts: [kept]).isEmpty, "Body text with its bytes kept is a row")
    }

    /// FR-27: every part with bytes that the body doesn't show is listed, in the message's order: an image no
    /// `cid:` link names, even one marked inline; a text file; bytes sent inside the message; an unnamed part. A
    /// part with no bytes to open isn't.
    @Test func everyPartTheBodyDoesntShowIsListed() {
        let parts = [
            part("1", "text/html", text: "<p>See <a href='cid:map@example.com'>the map</a></p>"),
            part("2", "image/png", filename: "map.png", attachmentID: "a2", contentID: "map@example.com"),
            part("3", "text/plain", filename: "notes.txt", attachmentID: "a3"),
            part("4", "text/calendar", inlineData: Data("BEGIN:VCALENDAR".utf8)),
            part("5", "application/zip", filename: "", attachmentID: "a5"),
            part("6", "application/pdf", filename: "empty.pdf"),
        ]
        let rows = AttachmentRow.rows(messageID: "m1", parts: parts)
        #expect(rows.map(\.partID) == ["2", "3", "4", "5"])
        #expect(rows.map(\.filename) == ["map.png", "notes.txt", "Attachment.ics", "Attachment.zip"])
        #expect(rows.map(\.systemImage) == ["photo", "doc.text", "calendar", "doc.zipper"])
    }

    @Test func onlyIdenticalCalendarBytesSuppressTheUnnamedCopy() {
        let bytes = Data("BEGIN:VCALENDAR\r\nEND:VCALENDAR\r\n".utf8)
        let alternative = part("0.2", "text/calendar", inlineData: bytes)
        let identical = part("1", "application/ics", filename: "invite.ics", inlineData: bytes)
        let distinct = part("1", "application/ics", filename: "invite.ics", inlineData: Data(repeating: 0, count: bytes.count))
        let onDemand = part("1", "application/ics", filename: "invite.ics", attachmentID: "a1", size: bytes.count)
        #expect(AttachmentRow.rows(messageID: "m1", parts: [alternative, identical]).map(\.partID) == ["1"])
        #expect(AttachmentRow.rows(messageID: "m1", parts: [alternative, distinct]).map(\.partID) == ["0.2", "1"])
        #expect(AttachmentRow.rows(messageID: "m1", parts: [alternative, onDemand]).map(\.partID) == ["0.2", "1"])
        #expect(AttachmentRow.rows(messageID: "m1", parts: [alternative]).map(\.filename) == ["Attachment.ics"])
    }

    @Test(arguments: ["text/calendar", "application/ics", "application/octet-stream"])
    func onlyDeclaredCalendarsDeduplicateWithAnExtensionlessFilename(mimeType: String) {
        let bytes = Data("BEGIN:VCALENDAR\r\nEND:VCALENDAR\r\n".utf8)
        let alternative = part("0.2", "text/calendar", inlineData: bytes)
        let named = part("1", mimeType, filename: "invite", inlineData: bytes)
        let rows = AttachmentRow.rows(messageID: "m1", parts: [alternative, named])
        #expect(rows.map(\.partID) == (mimeType == "application/octet-stream" ? ["0.2", "1"] : ["1"]))
        let namedICS = part("1", mimeType, filename: "invite.ics", inlineData: bytes)
        #expect(AttachmentRow.rows(messageID: "m1", parts: [alternative, namedICS]).map(\.filename) == ["invite.ics"])
    }

    /// Decision 0076: a part sent as plain bytes, with an image's name, is left out only when the message holds its
    /// bytes and they are an image of the type the name says. Any other keeps its row, so nothing is hidden.
    @Test func aGenericPartIsLeftOutOnlyIfItsBytesAreTheImageItsNameSays() throws {
        // One grey pixel.
        let png = try #require(Data(base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAAAAAA6fptVAAAACklEQVR4nGNoAAAAggCBd81ytgAAAABJRU5ErkJggg=="))
        func rows(_ filename: String, attachmentID: String? = nil, inlineData: Data?) -> [String] {
            AttachmentRow.rows(messageID: "m1", parts: [
                part("1", "text/html", text: "<img src='cid:logo@example.com'>"),
                part("2", "application/octet-stream", filename: filename, attachmentID: attachmentID,
                     contentID: "logo@example.com", inlineData: inlineData),
            ]).map(\.filename)
        }
        #expect(rows("logo.png", inlineData: png) == [])
        #expect(rows("logo.png", attachmentID: "a2", inlineData: nil) == ["logo.png"], "Its bytes aren't known yet")
        #expect(rows("logo.png", inlineData: Data("<html>Not an image</html>".utf8)) == ["logo.png"])
        #expect(rows("logo.jpeg", inlineData: png) == ["logo.jpeg"], "A PNG named as a JPEG")
    }

    @Test func anInvalidSourceSetKeepsTheImageAttachmentRow() {
        let parts = [
            part("1", "text/html", text: "<img srcset='cid:logo@example.com garbage'>"),
            part("2", "image/png", filename: "logo.png", attachmentID: "a2", contentID: "logo@example.com"),
        ]
        #expect(AttachmentRow.rows(messageID: "m1", parts: parts).map(\.filename) == ["logo.png"])
    }

    /// FR-27: a row names the file safely and reads its size as the Files app does.
    @Test func aRowShowsASafeNameAndAReadableSize() throws {
        let parts = [part("2", "application/octet-stream", filename: "../../report.pdf", attachmentID: "a2",
                          size: 2_500_000)]
        let row = try #require(AttachmentRow.rows(messageID: "m1", parts: parts).first)
        #expect(row.filename == "report.pdf")
        #expect(row.originalFilename == "../../report.pdf")
        #expect(row.sizeText == ByteCountFormatter.string(fromByteCount: 2_500_000, countStyle: .file))
        #expect(row.sizeText.contains("MB"))
        #expect(row.systemImage == "doc.richtext", "A generic type takes its icon from the name")
    }
}
