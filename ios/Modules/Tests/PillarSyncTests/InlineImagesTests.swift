import Foundation
import PillarStore
import PillarSync
import Testing

/// FR-27: which parts a message's HTML shows inline (`InlineImages`), the one rule the web view, the attachment list
/// (PILLAR-125) and sync (PILLAR-140) share. Made-up parts on example.com.
struct InlineImagesTests {
    private static func html(_ markup: String, partID: String = "1") -> MessagePart {
        MessagePart(partID: partID, mimeType: "text/html", text: markup, size: markup.utf8.count)
    }

    private static func image(_ partID: String, contentID: String?, inline: Bool = true) -> MessagePart {
        MessagePart(partID: partID, mimeType: "image/png", filename: "image\(partID).png", attachmentID: "att-\(partID)",
                    size: 10, contentID: contentID, isInline: inline)
    }

    private static let logo = image("2", contentID: "logo.1@mail.example.com")
    private static let photo = image("3", contentID: "photo.2@mail.example.com")
    private static let pdf = MessagePart(
        partID: "4", mimeType: "application/pdf", filename: "agenda.pdf", attachmentID: "att-4", size: 10)

    private func shown(_ parts: [MessagePart]) -> [String] {
        InlineImages.shownInline(in: parts).map(\.partID)
    }

    /// FR-27: a part an `<img src="cid:...">` names is shown inline; an attachment with no Content-ID isn't.
    @Test func aPartTheHTMLNamesIsShownInline() {
        let body = Self.html(#"<p>Agenda</p><img src="cid:logo.1@mail.example.com" alt="">"#)
        #expect(shown([body, Self.logo, Self.pdf]) == ["2"])
    }

    /// FR-27: every way markup names a part: quoted either way or not at all, in another attribute, in a CSS `url()`,
    /// percent-encoded (RFC 2392), with angle brackets left on, and in another case.
    @Test(arguments: [
        #"<img src="cid:logo.1@mail.example.com">"#,
        #"<img src='cid:logo.1@mail.example.com'>"#,
        #"<img id='logo'src='cid:logo.1@mail.example.com'>"#,
        #"<img id="logo"srcset='cid:logo.1@mail.example.com 1x'>"#,
        #"<img src=cid:logo.1@mail.example.com>"#,
        #"<img SRC = "CID:logo.1@mail.example.com">"#,
        #"<img srcset="data:image/png;base64,aaaa 1x, cid:logo.1@mail.example.com 2x">"#,
        #"<img srcset="cid:photo.2@mail.example.com garbage, cid:logo.1@mail.example.com .5x">"#,
        #"<img srcset="cid:logo.1@mail.example.com 800w 600h">"#,
        #"<picture><source srcset='cid:logo.1&#64;mail.example.com 800w'><img></picture>"#,
        #"<img srcset=cid:logo.1@mail.example.com>"#,
        #"<table background="cid:logo.1@mail.example.com"><tr><td>x</td></tr></table>"#,
        #"<div style="background-image: url('cid:logo.1@mail.example.com')">x</div>"#,
        #"<div style="background: url( cid:logo.1@mail.example.com )">x</div>"#,
        #"<img src="cid:logo.1%40mail.example.com">"#,
        #"<img src="cid:%3Clogo.1@mail.example.com%3E">"#,
        #"<img src="cid:LOGO.1@Mail.Example.com">"#,
    ])
    func everyWayMarkupNamesAPart(markup: String) {
        #expect(InlineImages.shownInline(in: [Self.html(markup), Self.logo, Self.photo],
                                        includingResponsiveCandidates: true).map(\.partID) == ["2"])
    }

    /// A part with a Content-ID that no `cid:` link names, even one marked inline, is an attachment; so is a part
    /// named only in the mail's text, which is no link.
    @Test func aPartNoLinkNamesIsNotShownInline() {
        let unnamed = Self.html("<p>No pictures here.</p>")
        #expect(shown([unnamed, Self.logo, Self.photo]).isEmpty)
        let inText = Self.html("<p>The logo is cid:logo.1@mail.example.com in the source.</p>")
        #expect(shown([inText, Self.logo]).isEmpty)
        let other = Self.html(#"<img src="cid:someone-else@mail.example.com">"#)
        #expect(shown([other, Self.logo]).isEmpty)
    }

    /// FR-27: a `cid:` in a link, an HTML comment or plain text shows nothing, and a part that isn't an image never
    /// shows inline, so a linked PDF stays in the attachment list.
    @Test(arguments: [
        #"<a href="cid:agenda@mail.example.com">the agenda</a><a href="cid:logo.1@mail.example.com">logo</a>"#,
        #"<!-- <img src="cid:logo.1@mail.example.com"> -->"#,
        #"<!--[if gte vml 1]><v:imagedata src="cid:logo.1@mail.example.com"><![endif]-->"#,
        "<p>x = cid:logo.1@mail.example.com, code = cid:agenda@mail.example.com</p>",
        #"<img src="cid:agenda@mail.example.com">"#,
        #"<img data-src="cid:logo.1@mail.example.com" data-srcset="cid:logo.1@mail.example.com 2x">"#,
        #"<img alt='srcset="cid:logo.1@mail.example.com 2x"'>"#,
        #"<p>srcset="cid:logo.1@mail.example.com 2x"</p>"#,
        #"<img srcset="https://example.com/a.png cid:logo.1@mail.example.com">"#,
        #"<img srcset="cid:logo.1@mail.example.com garbage">"#,
        #"<img srcset="cid:logo.1@mail.example.com 1x 2x">"#,
        #"<img srcset="cid:logo.1@mail.example.com 1x 800w">"#,
        #"<img srcset="cid:logo.1@mail.example.com 600h">"#,
        #"<img srcset="cid:logo.1@mail.example.com 0w">"#,
        #"<img srcset="cid:logo.1@mail.example.com -1x">"#,
        #"<img srcset="other.png bad(, cid:logo.1@mail.example.com 2x">"#,
        #"<video><source srcset='cid:logo.1@mail.example.com 1x'></video><img>"#,
        #"<picture><source srcset='cid:logo.1@mail.example.com 1x'></picture><img>"#,
        #"<picture><video><source srcset='cid:logo.1@mail.example.com 1x'></video><img></picture>"#,
        #"<picture><img><source srcset='cid:logo.1@mail.example.com 1x'></picture>"#,
    ])
    func onlyImageReferencesToImagePartsShowInline(markup: String) {
        let linkedPDF = MessagePart(partID: "4", mimeType: "application/pdf", filename: "agenda.pdf",
                                    attachmentID: "att-4", size: 10, contentID: "agenda@mail.example.com")
        #expect(InlineImages.shownInline(in: [Self.html(markup), Self.logo, linkedPDF],
                                        includingResponsiveCandidates: true).isEmpty)
    }

    /// Several parts, named in any order and more than once, come back once each in the message's order; a part
    /// with no Content-ID never matches, and a plain text mail shows nothing inline.
    @Test func severalPartsComeBackInTheMessagesOrder() {
        let body = Self.html("""
            <img src="cid:photo.2@mail.example.com"><img src="cid:logo.1@mail.example.com">
            <img src="cid:photo.2@mail.example.com"><img src="cid:">
            """)
        let noID = Self.image("5", contentID: nil)
        #expect(shown([body, Self.logo, noID, Self.photo, Self.pdf]) == ["2", "3"])
        let plain = MessagePart(partID: "0", mimeType: "text/plain", text: "cid:logo.1@mail.example.com", size: 28)
        #expect(shown([plain, Self.logo]).isEmpty)
    }

    /// Links in every HTML body part count, and an HTML file sent as an attachment is not a body.
    @Test func onlyHTMLBodyPartsName() {
        let first = Self.html("<p>Hi</p>", partID: "1.1")
        let second = Self.html(#"<img src="cid:photo.2@mail.example.com">"#, partID: "1.2")
        #expect(shown([first, second, Self.logo, Self.photo]) == ["3"])
        let attachedPage = MessagePart(
            partID: "6", mimeType: "text/html", filename: "page.html", text: #"<img src="cid:logo.1@mail.example.com">"#,
            size: 40)
        #expect(shown([attachedPage, Self.logo]).isEmpty)
    }

    /// FR-27: a `cid:` URL as the web view asks for it finds its part by the same matching, and nothing else does.
    @Test func aURLFindsItsPart() throws {
        let parts = [Self.logo, Self.photo]
        let url = try #require(URL(string: "cid:photo.2%40mail.example.com"))
        #expect(InlineImages.part(named: url, in: parts)?.partID == "3")
        #expect(InlineImages.part(named: try #require(URL(string: "CID:LOGO.1@mail.example.com")), in: parts)?
            .partID == "2")
        #expect(InlineImages.part(named: try #require(URL(string: "cid:none@mail.example.com")), in: parts) == nil)
        #expect(InlineImages.part(named: try #require(URL(string: "https://mail.example.com/logo.1")), in: parts) == nil)
    }
}
