    /// The web view serves only the parts the HTML shows inline: a `cid:` URL for the PDF attachment, which the
    /// markup doesn't link, gets nothing.
    @Test func onlyPartsShownInlineAreServed() async throws {
        let cache = CountingCache(onDisk: ["2": logoPNG, "3": Data("%PDF-1.4".utf8)])
        let images = MailImages(messageID: InlineFixture.messageID, parts: InlineFixture.parts, cache: cache)
        #expect(images.parts.map(\.partID) == ["2"])
        let logo = try await images.image(for: try #require(URL(string: "cid:\(InlineFixture.contentID)")))
        #expect(logo.data == logoPNG && logo.mimeType == "image/png")
        await #expect(throws: MailImages.Failure.noSuchPart) {
            try await images.image(for: try #require(URL(string: "cid:agenda@mail.example.com")))
        }
    }
