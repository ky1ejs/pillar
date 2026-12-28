import Foundation
import PillarStore
import Testing
@testable import PillarSync

/// FR-27: the charset fixes the odd-mail set needed (PILLAR-126). Gmail undoes a part's transfer encoding but not
/// its charset, and the label on the part is often missing or wrong.
struct MessageCharsetTests {
    /// The text a one-part message of `mimeType` decodes to, with `contentType` as the part's header (none if nil).
    private func decoded(_ bytes: Data, mimeType: String = "text/html", contentType: String?) throws -> String? {
        let headers = contentType.map { #"[{"name": "Content-Type", "value": "\#($0)"}]"# } ?? "[]"
        let data = bytes.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        let json = """
            {"id": "m1", "threadId": "t1", "payload": {"partId": "", "mimeType": "\(mimeType)", "headers": \(headers),
             "body": {"size": \(bytes.count), "data": "\(data)"}}}
            """
        let message = try JSONDecoder().decode(GmailMessage.self, from: Data(json.utf8))
        return message.bodyParts.first?.text
    }

    /// A part labelled ISO-8859-1 whose bytes are UTF-8 (odd mail 6) reads as UTF-8, not as "RÃ©sumÃ©".
    @Test func utf8LabelledLatin1ReadsAsUTF8() throws {
        let text = "<p>Résumé attached — ✓</p>"
        #expect(try decoded(Data(text.utf8), contentType: "text/html; charset=ISO-8859-1") == text)
        #expect(try decoded(Data(text.utf8), mimeType: "text/plain", contentType: "text/plain; charset=us-ascii") == text)
    }

    /// A part labelled ISO-8859-1 holding Windows-1252's curly quotes and dash (odd mail 4) reads them, as browsers
    /// do, rather than as invisible control characters.
    @Test func latin1LabelReadsAsWindows1252() throws {
        let bytes = Data([0x91, 0x73, 0x69, 0x78, 0x92, 0x20, 0x96, 0x20, 0x63, 0x61, 0x66, 0xE9]) // ‘six’ – café
        #expect(try decoded(bytes, contentType: "text/html; charset=\\\"iso-8859-1\\\"") == "‘six’ – café")
        // A byte Windows-1252 leaves undefined still decodes, as Latin-1.
        #expect(try decoded(Data([0x81, 0x41]), contentType: "text/html; charset=latin1") == "\u{81}A")
    }

    /// HTML with no charset in its header (odd mail 7), or a wrong one, reads the charset its own `<meta>` names.
    @Test func htmlWithNoOrAWrongCharsetUsesItsMetaTag() throws {
        let text = "来週の月曜日は休みです。"
        for meta in [#"<meta charset="shift_jis">"#,
                     #"<meta http-equiv="Content-Type" content="text/html; charset=Shift_JIS">"#] {
            let html = "<html><head>\(meta)</head><body><p>\(text)</p></body></html>"
            let bytes = try #require(html.data(using: .shiftJIS))
            #expect(try decoded(bytes, contentType: "text/html")?.contains(text) == true, "\(meta)")
            #expect(try decoded(bytes, contentType: "text/html; charset=utf-8")?.contains(text) == true, "\(meta)")
            #expect(try decoded(bytes, contentType: nil)?.contains(text) == true, "\(meta)")
        }
        // Plain text isn't HTML: a meta tag in it names nothing.
        let plain = try #require("<meta charset=\"shift_jis\"> café".data(using: .isoLatin1))
        #expect(try decoded(plain, mimeType: "text/plain", contentType: "text/plain") == "<meta charset=\"shift_jis\"> café")
    }

    /// A correct label still wins where the bytes aren't UTF-8: Shift_JIS (odd mail 5), and ISO-2022-JP, whose bytes
    /// are all ASCII and so are valid UTF-8.
    @Test func aCorrectLabelStillDecodes() throws {
        let text = "会議は金曜日の午後三時です。"
        let shiftJIS = try #require(text.data(using: .shiftJIS))
        #expect(try decoded(shiftJIS, contentType: "text/html; charset=Shift_JIS") == text)
        let jis = try #require(text.data(using: .iso2022JP))
        #expect(!jis.contains { $0 >= 0x80 })
        #expect(try decoded(jis, mimeType: "text/plain", contentType: "text/plain; charset=ISO-2022-JP") == text)
    }
}
