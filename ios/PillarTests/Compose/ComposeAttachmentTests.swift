import Foundation
import PillarStore
import PillarSync
import Synchronization
import Testing
import UniformTypeIdentifiers
@testable import Pillar

/// Attachments in compose (FR-24, PILLAR-132): adding and removing them, their files beside the draft, a forward's
/// attachments fetched through the attachment cache at Send, and the refusals before any request. On the fake sender
/// and fake caches; made-up people and files on example.com.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct ComposeAttachmentTests {
    private func model(
        sender: any MailSender = FakeMailSender(), drafts: DraftStore = .temporary(),
        cache: any AttachmentCaching = FakeAttachmentCache(), draft: Draft? = nil, prefilled: Draft? = nil
    ) throws -> ComposeModel {
        ComposeModel(
            store: try ComposeFixture.store(), sender: sender, drafts: drafts, cache: cache, draft: draft,
            prefilled: prefilled)
    }

    /// A file on disk, as the file importer hands one over.
    private func pickedFile(_ name: String, _ contents: Data) throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "PickedFile-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: name, directoryHint: .notDirectory)
        try contents.write(to: url)
        return url
    }

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    /// The fixture's receipt: a stored message with a text body, a text attachment and an image attachment.
    private static let receipt = Message(
        id: "m-receipt-1", threadID: "t-receipt", internalDate: Date(timeIntervalSince1970: 1_766_000_000),
        labelIDs: ["INBOX"], snippet: "",
        headers: MessageHeaders(
            subject: "Your receipt for December", from: EmailAddress(name: "Billing", address: "billing@example.com"),
            to: [EmailAddress(address: "sam@example.com")]))
    private static let receiptParts = [
        MessagePart(partID: "0", mimeType: "text/plain", text: "Thanks.", size: 12),
        MessagePart(
            partID: "1", mimeType: "text/plain", filename: "receipt.txt", attachmentID: "att-1",
            size: 9),
        MessagePart(
            partID: "2", mimeType: "image/png", filename: "voucher.png", attachmentID: "att-2",
            size: 4),
    ]
    private static let receiptBytes = ["1": Data("Receipt\n!".utf8), "2": Data([0x89, 0x50, 0x4E, 0x47])]

    private func forward(cache: any AttachmentCaching, sender: any MailSender = FakeMailSender(),
                         drafts: DraftStore = .temporary()) throws -> ComposeModel {
        let draft = ReplyRules.draft(
            .forward, to: Self.receipt, parts: Self.receiptParts, addresses: [ComposeFixture.primary])
        let model = try model(sender: sender, drafts: drafts, cache: cache, prefilled: draft)
        model.to = "dev@example.com"
        return model
    }

    // MARK: Adding and removing

    /// FR-24: a picked file is copied beside the draft and shows as a row with its name and size; the draft keeps
    /// it. Removing it removes the row and its file.
    @Test func fr24APickedFileIsAttachedBesideTheDraftAndRemoved() throws {
        let drafts = DraftStore.temporary()
        let model = try model(drafts: drafts)
        let contents = Data("Stall list: bakes, bikes, books.\n".utf8)
        let source = try pickedFile("Stall list.txt", contents)

        #expect(model.attachFile(at: source))

        let attachment = try #require(model.attachments.first)
        #expect(model.attachments.count == 1)
        #expect(attachment.filename == "Stall list.txt")
        #expect(attachment.mimeType == "text/plain")
        #expect(attachment.size == contents.count)
        #expect(attachment.source == .file)
        #expect(model.detail(of: attachment) == ByteCountFormatter.string(
            fromByteCount: Int64(contents.count), countStyle: .file))
        let kept = drafts.fileURL(of: attachment.id, draft: model.id)
        #expect(try Data(contentsOf: kept) == contents)
        #expect(exists(source), "The picked file was moved, not copied")
        #expect(drafts.load()?.attachments == [attachment], "The draft doesn't keep the attachment")
        #expect(model.hasContent, "A mail with only an attachment isn't worth keeping")

        model.removeAttachment(attachment.id)
        #expect(model.attachments.isEmpty)
        #expect(!exists(kept), "The removed attachment's file stayed")
        #expect(drafts.load() == nil, "An empty mail is still kept")
    }

    /// FR-24: a photo from the photo picker is kept as its bytes, named for its type and numbered so no two share a
    /// name; two attachments show in the order they were added.
    @Test func fr24PhotosAreNamedForTheirTypeAndKeptInOrder() throws {
        let drafts = DraftStore.temporary()
        let model = try model(drafts: drafts)
        model.to = "ada@example.com"
        let first = ComposeModel.photoFilename(type: .jpeg, taken: model.attachments.map(\.filename))
        #expect(first == "Photo.jpeg")
        #expect(model.attach(Data([1, 2, 3]), filename: first, mimeType: "image/jpeg"))
        let second = ComposeModel.photoFilename(type: .jpeg, taken: model.attachments.map(\.filename))
        #expect(second == "Photo 2.jpeg")
        #expect(model.attach(Data([4, 5]), filename: second, mimeType: "image/jpeg"))

        #expect(model.attachments.map(\.filename) == ["Photo.jpeg", "Photo 2.jpeg"])
        #expect(model.attachments.map(\.size) == [3, 2])
        #expect(ComposeModel.photoFilename(type: .png, taken: []) == "Photo.png")
        #expect(drafts.load()?.attachments.count == 2)
    }

    /// A file's type comes from its name's extension, and an unknown one sends as bytes.
    @Test func aFilesTypeComesFromItsExtension() {
        #expect(ComposeModel.mimeType(forFilename: "plan.pdf") == "application/pdf")
        #expect(ComposeModel.mimeType(forFilename: "photo.PNG") == "image/png")
        #expect(ComposeModel.mimeType(forFilename: "notes") == "application/octet-stream")
        #expect(ComposeModel.mimeType(forFilename: "data.zzzunknown") == "application/octet-stream")
    }

    /// A file that can't be read attaches nothing and says so.
    @Test func aFileThatCantBeReadAttachesNothing() throws {
        let model = try model()
        let missing = FileManager.default.temporaryDirectory.appending(path: "Missing-\(UUID().uuidString).txt")
        #expect(!model.attachFile(at: missing))
        #expect(model.attachments.isEmpty)
        #expect(model.statusMessage == ComposeModel.attachFailedMessage)
    }

    // MARK: Files beside the draft

    /// FR-24: a sent mail carries each attachment's bytes, name and type, and its files are removed with the draft.
    @Test func fr24ASendCarriesTheBytesAndRemovesTheFiles() async throws {
        let drafts = DraftStore.temporary()
        let sender = FakeMailSender()
        let model = try model(sender: sender, drafts: drafts)
        model.to = "ada@example.com"
        let bytes = Data((0..<300).map { UInt8($0 % 256) })
        model.attach(bytes, filename: "Hall plan.png", mimeType: "image/png")
        let folder = drafts.attachmentsFolder(draft: model.id)
        #expect(exists(folder))

        await model.send()

        #expect(model.status == .sent)
        let sent = try #require(sender.sent.first)
        #expect(sent.mail.attachments == [OutgoingAttachment(filename: "Hall plan.png", mimeType: "image/png", data: bytes)])
        #expect(!exists(folder), "The sent draft's files stayed")
        #expect(drafts.load() == nil)
    }

    /// Discard removes the draft's attachment files with it.
    @Test func discardRemovesTheFiles() throws {
        let drafts = DraftStore.temporary()
        let model = try model(drafts: drafts)
        model.attach(Data("x".utf8), filename: "x.txt", mimeType: "text/plain")
        let folder = drafts.attachmentsFolder(draft: model.id)
        #expect(exists(folder))

        try model.discard()

        #expect(!exists(folder))
        #expect(drafts.load() == nil)
    }

    /// Keeping another mail's draft removes the attachment files of the draft it replaces, so none are left behind
    /// with no draft to name them.
    @Test func keepingAnotherDraftRemovesTheOldOnesFiles() throws {
        let drafts = DraftStore.temporary()
        let old = try model(drafts: drafts)
        old.attach(Data("x".utf8), filename: "x.txt", mimeType: "text/plain")
        let oldFolder = drafts.attachmentsFolder(draft: old.id)
        #expect(exists(oldFolder))

        var other = Draft(id: UUID())
        other.to = "dev@example.com"
        drafts.save(other)

        #expect(!exists(oldFolder))
        #expect(drafts.load()?.id == other.id)
    }

    /// A draft file written before attachments existed still reads, with none.
    @Test func aDraftFromBeforeAttachmentsStillReads() throws {
        let drafts = DraftStore.temporary()
        let id = UUID()
        let json = """
            {"id":"\(id.uuidString)","to":"ada@example.com","cc":"","bcc":"","subject":"Hi","body":"","unconfirmed":false}
            """
        try Data(json.utf8).write(to: drafts.url)
        let draft = try #require(drafts.load())
        #expect(draft.id == id)
        #expect(draft.to == "ada@example.com")
        #expect(draft.attachments.isEmpty)
        #expect(draft.kind == nil)
    }

    // MARK: A forward's attachments

    /// FR-24: a forward starts with the original's attachments, not yet fetched, and a reply with none.
    @Test func fr24AForwardStartsWithTheOriginalsAttachments() throws {
        let draft = ReplyRules.draft(
            .forward, to: Self.receipt, parts: Self.receiptParts, addresses: [ComposeFixture.primary])
        #expect(draft.attachments.map(\.filename) == ["receipt.txt", "voucher.png"])
        #expect(draft.attachments.map(\.mimeType) == ["text/plain", "image/png"])
        #expect(draft.attachments.map(\.size) == [9, 4])
        #expect(draft.attachments.map(\.source) == [
            DraftAttachment.Source.original(messageID: "m-receipt-1", partID: "1"),
            .original(messageID: "m-receipt-1", partID: "2"),
        ])
        let reply = ReplyRules.draft(.reply, to: Self.receipt, parts: Self.receiptParts, addresses: [])
        #expect(reply.attachments.isEmpty)
    }

    /// FR-24: Send fetches a forward's attachments through the cache, then sends them with the original's bytes;
    /// nothing is fetched before Send (PILLAR-D46, B).
    @Test func fr24AForwardsAttachmentsAreFetchedAtSendAndSent() async throws {
        let cache = FakeAttachmentCache(bytes: ["m-receipt-1": Self.receiptBytes])
        let sender = FakeMailSender()
        let model = try forward(cache: cache, sender: sender)
        #expect(await cache.requests.isEmpty, "An attachment was fetched before Send")

        await model.send()

        #expect(model.status == .sent)
        #expect(await cache.requests.map(\.partID) == ["1", "2"])
        let sent = try #require(sender.sent.first)
        #expect(sent.mail.attachments == [
            OutgoingAttachment(filename: "receipt.txt", mimeType: "text/plain", data: Self.receiptBytes["1"]!),
            OutgoingAttachment(filename: "voucher.png", mimeType: "image/png", data: Self.receiptBytes["2"]!),
        ])
    }

    /// FR-24: while Send fetches an attachment its row says it is downloading; once fetched it is kept beside the
    /// draft.
    @Test func fr24AFetchShowsItsProgressOnTheRow() async throws {
        let cache = HeldAttachmentCache(bytes: Self.receiptBytes)
        let drafts = DraftStore.temporary()
        let model = try forward(cache: cache, sender: HeldSender(), drafts: drafts)
        let first = try #require(model.attachments.first)

        let send = Task { await model.send() }
        for _ in 0..<100 where model.attachmentStates[first.id] == nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.attachmentStates[first.id] == .fetching)
        #expect(model.detail(of: first).hasSuffix("downloading…"))
        #expect(model.isSending)
        cache.release()
        for _ in 0..<100 where model.attachments.contains(where: { $0.source != .file }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.attachments.allSatisfy { $0.source == .file })
        #expect(model.attachmentStates.isEmpty)
        #expect(try drafts.fileData(of: first.id, draft: model.id) == Self.receiptBytes["1"])
        send.cancel()
    }

    /// FR-24, PILLAR-D45 A: with no connection, an attachment not on the phone can't be fetched: Send says so,
    /// sends nothing, and the row says why. Removing that row lets the mail go without it.
    @Test func fr24AnAttachmentThatCantBeFetchedStopsTheSendUntilRemoved() async throws {
        let cache = HeldAttachmentCache(bytes: Self.receiptBytes, failing: ["2"])
        cache.release()
        let sender = FakeMailSender()
        let drafts = DraftStore.temporary()
        let model = try forward(cache: cache, sender: sender, drafts: drafts)
        let voucher = try #require(model.attachments.last)

        await model.send()

        #expect(model.status == .failed(ComposeModel.message(for: ComposeModel.AttachmentFetchError.needsConnection)))
        #expect(sender.sent.isEmpty, "A mail went without its attachment")
        #expect(model.attachmentStates == [voucher.id: .needsConnection])
        #expect(model.detail(of: voucher) == "Needs a connection to download")
        let kept = try #require(drafts.load())
        #expect(!kept.unconfirmed, "A send that never went is marked unconfirmed")
        #expect(kept.attachments.first?.source == .file, "The fetched attachment isn't kept beside the draft")

        model.removeAttachment(voucher.id)
        #expect(model.status == .editing)
        await model.send()
        #expect(model.status == .sent)
        #expect(sender.sent.first?.mail.attachments.map(\.filename) == ["receipt.txt"])
    }

    // MARK: Previews (PILLAR-210)

    /// Each preview reads its name, its size and how its fetch is going, if it is, to VoiceOver.
    @Test func aPreviewsLabelHasItsNameSizeAndState() async throws {
        let cache = HeldAttachmentCache(bytes: Self.receiptBytes, failing: ["2"])
        let model = try forward(cache: cache, sender: HeldSender())
        let receipt = try #require(model.attachments.first)
        let voucher = try #require(model.attachments.last)
        let size = { (bytes: Int) in ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file) }
        #expect(model.accessibilityLabel(of: receipt) == "receipt.txt, \(size(9))")
        #expect(ComposeModel.loadingPhotoLabel == "Photo, loading")

        let send = Task { await model.send() }
        for _ in 0..<100 where model.attachmentStates[receipt.id] == nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.accessibilityLabel(of: receipt) == "receipt.txt, \(size(9)), downloading")
        cache.release()
        await send.value
        #expect(model.accessibilityLabel(of: voucher) == "voucher.png, \(size(4)), needs a connection to download")
    }

    /// An image's thumbnail is made from its kept file only: a picked image's file beside the draft, never a
    /// forward's original, which isn't fetched until Send, and no other kind of file.
    @Test func aThumbnailIsMadeOnlyFromAnImagesKeptFile() throws {
        let drafts = DraftStore.temporary()
        let model = try model(drafts: drafts)
        model.attachTestFile()
        model.attachTestFile()
        let notes = try #require(model.attachments.first)
        let plan = try #require(model.attachments.last)
        #expect(model.thumbnailFile(of: notes) == nil, "A text file has a thumbnail")
        #expect(model.thumbnailFile(of: plan) == drafts.fileURL(of: plan.id, draft: model.id))

        let forward = try forward(cache: FakeAttachmentCache())
        let voucher = try #require(forward.attachments.last)
        #expect(voucher.mimeType == "image/png")
        #expect(forward.thumbnailFile(of: voucher) == nil, "A forward's original has a thumbnail before it is fetched")
    }

    /// The thumbnail is made off the main thread, from the file, as a square of the side asked: a wide image's
    /// middle, so the filled preview is no wider than its square, nor its frame for VoiceOver (PILLAR-333). One no
    /// larger than asked is its shorter side square. A file that isn't an image gives none.
    @Test func aThumbnailIsMadeOffTheMainThreadAsASquareOfItsSide() async throws {
        let png = try pickedFile("Hall plan.png", FakeGmailServer.logo)
        let image = try #require(await ComposeAttachmentThumbnail.thumbnail(of: png, side: 40))
        #expect(image.width == 40 && image.height == 40, "The 160 by 48 logo's thumbnail is \(image.width) by \(image.height)")
        let small = try #require(await ComposeAttachmentThumbnail.thumbnail(of: png, side: 120))
        #expect(small.width == 48 && small.height == 48, "Got \(small.width) by \(small.height)")
        let text = try pickedFile("notes.txt", Data("Not an image.\n".utf8))
        #expect(await ComposeAttachmentThumbnail.thumbnail(of: text, side: 40) == nil)
    }

    /// Each preview's state renders: an image with its thumbnail, a file with its type's icon, one downloading, one
    /// that needs a connection, one that failed, and a photo still loading.
    @Test func eachPreviewStateRenders() async throws {
        let png = try pickedFile("Hall plan.png", FakeGmailServer.logo)
        let image = try #require(await ComposeAttachmentThumbnail.thumbnail(of: png, side: 40))
        try render(ComposeAttachmentThumbnail(file: png, systemImage: "photo", thumbnail: image))
        let states: [(String, String, ComposeModel.AttachmentState?, URL?)] = [
            ("Hall plan.png", "image/png", nil, png),
            ("Café notes.txt", "text/plain", nil, nil),
            ("receipt.txt", "text/plain", .fetching, nil),
            ("voucher.png", "image/png", .needsConnection, nil),
            ("A very long name for a made-up file of the spring fair.pdf", "application/pdf", .failed, nil),
        ]
        for (index, (name, type, state, file)) in states.enumerated() {
            try render(ComposeAttachmentPreview(
                filename: name, mimeType: type, detail: "12 KB", state: state, thumbnailFile: file,
                accessibilityLabel: name, index: index, canRemove: true) {})
        }
        try render(ComposeLoadingPhotoPreview(index: 0))
    }

    /// A sheet with a photo and a file under its message renders.
    @Test func aSheetWithPreviewsRenders() throws {
        let model = try model()
        model.attachTestFile()
        model.attachTestFile()
        try render(ComposeView(model: model) {})
    }

    /// Photos and Files are off while the mail can't change: while it sends, and once it has gone.
    @Test func attachingIsOffWhileTheMailCantChange() async throws {
        let sender = HeldSender()
        let model = try model(sender: sender)
        model.to = "ada@example.com"
        #expect(model.canAttach)
        let send = Task { await model.send() }
        for _ in 0..<100 where sender.calls == 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.isSending)
        #expect(!model.canAttach, "Attaching is on while the mail sends")
        sender.release()
        await send.value
        #expect(model.status == .sent)
        #expect(!model.canAttach, "Attaching is on once the mail has gone")
    }

    // MARK: Gmail's limit

    /// Send refuses a mail whose attachments alone are over Gmail's 25 MB limit once encoded, before any fetch or
    /// send; one at the limit goes on to the sender, which checks the built message exactly.
    @Test func aMailOverTheLimitIsRefusedBeforeAnyRequest() async throws {
        #expect(OutgoingMail.maxMessageBytes == 25 * 1024 * 1024)
        let cache = FakeAttachmentCache(bytes: ["m-big": ["1": Data()]])
        let sender = FakeMailSender()
        // A part whose base64 alone, in lines of 76 with CRLF, is one byte over the limit.
        var size = OutgoingMail.maxMessageBytes / 78 * 57
        while OutgoingMail.minimumEncodedSize(attachmentSizes: [size], text: "") <= OutgoingMail.maxMessageBytes {
            size += 1
        }
        var draft = Draft(id: UUID())
        draft.to = "ada@example.com"
        draft.attachments = [DraftAttachment(
            id: UUID(), filename: "big.bin", mimeType: "application/octet-stream", size: size,
            source: .original(messageID: "m-big", partID: "1"))]
        let model = try model(sender: sender, cache: cache, draft: draft)

        await model.send()

        #expect(model.status == .failed(ComposeModel.message(for: SendError.tooLarge)))
        #expect(model.statusMessage?.contains("25 MB") == true)
        #expect(await cache.requests.isEmpty, "An attachment was fetched for a mail over the limit")
        #expect(sender.sent.isEmpty)

        // At the limit by this count, the mail isn't refused here: the sender checks the message it builds.
        let atLimit = OutgoingMail.minimumEncodedSize(attachmentSizes: [size - 1], text: "")
        #expect(atLimit <= OutgoingMail.maxMessageBytes)
    }

    // MARK: Photos still loading

    /// FR-24: a new mail whose only content is a photo still loading asks before Cancel closes it.
    @Test func fr24ANewMailWithOnlyALoadingPhotoAsksBeforeClosing() throws {
        let model = try model()
        let photo = HeldPhoto(FakeGmailServer.logo)
        model.attachPhotos([ComposeModel.PickedPhoto(type: .png, load: photo.load)])

        #expect(model.asksBeforeClosing, "Cancel drops a photo still loading without asking")
        model.close()
        photo.release()
    }

    /// FR-24: while a photo loads, the keep-or-discard dialog says Keep Draft won't keep it; once loaded, it's kept.
    @Test func fr24TheKeepDialogSaysAPhotoStillLoadingWontBeKept() async throws {
        let drafts = DraftStore.temporary()
        let model = try model(drafts: drafts)
        let photo = HeldPhoto(FakeGmailServer.logo)
        let load = try #require(model.attachPhotos([ComposeModel.PickedPhoto(type: .png, load: photo.load)]))

        #expect(model.keepDraftNote == "A photo is still loading and won't be kept.")
        photo.release()
        await load.value
        #expect(model.keepDraftNote == nil)
        #expect(drafts.load()?.attachments.map(\.filename) == ["Photo.png"])
    }

    /// FR-24: a picked photo shows as a loading row and Send is off until it is attached, so a tap on Send before
    /// its bytes are in sends nothing; once they are, the mail goes with the photo.
    @Test func fr24SendIsOffWhileAPhotoLoadsAndThenTheMailGoesWithIt() async throws {
        let sender = FakeMailSender()
        let drafts = DraftStore.temporary()
        let model = try model(sender: sender, drafts: drafts)
        model.to = "ada@example.com"
        let photo = HeldPhoto(FakeGmailServer.logo)

        let load = try #require(model.attachPhotos([ComposeModel.PickedPhoto(type: .png, load: photo.load)]))

        #expect(model.loadingPhotos.count == 1)
        #expect(model.attachments.isEmpty)
        #expect(!model.canSend, "Send is on while a photo loads")
        #expect(!model.canStepAside, "A link would drop the photo")
        await model.send()
        #expect(sender.sent.isEmpty, "A mail went while its photo was loading")
        #expect(model.status == .editing)

        photo.release()
        await load.value

        #expect(model.loadingPhotos.isEmpty)
        #expect(model.attachments.map(\.filename) == ["Photo.png"])
        #expect(model.canSend)
        await model.send()
        #expect(model.status == .sent)
        #expect(sender.sent.first?.mail.attachments.map(\.data) == [FakeGmailServer.logo])
    }

    /// Discard while a photo loads: the load is stopped, and nothing that ends after it, a load or an attach, keeps
    /// the discarded draft again or touches the next mail's draft and its files.
    @Test func aPhotoThatLoadsAfterDiscardKeepsNothing() async throws {
        let drafts = DraftStore.temporary()
        let discarded = try model(drafts: drafts)
        discarded.to = "ada@example.com"
        let photo = HeldPhoto(FakeGmailServer.logo)
        let load = try #require(discarded.attachPhotos([ComposeModel.PickedPhoto(type: .png, load: photo.load)]))

        try discarded.discard()

        #expect(discarded.loadingPhotos.isEmpty)
        #expect(drafts.load() == nil)
        // The next mail, kept with a file of its own.
        let next = try model(drafts: drafts)
        next.to = "bruno@example.com"
        let bytes = Data("Made-up stall list.\n".utf8)
        #expect(next.attach(bytes, filename: "Stalls.txt", mimeType: "text/plain"))
        let file = try #require(next.attachments.first)

        photo.release()
        await load.value
        #expect(!discarded.attach(bytes, filename: "Late.txt", mimeType: "text/plain"),
                "A discarded mail took an attachment")

        #expect(discarded.attachments.isEmpty)
        #expect(!exists(drafts.attachmentsFolder(draft: discarded.id)), "The discarded mail's files came back")
        let kept = try #require(drafts.load())
        #expect(kept.id == next.id, "The discarded draft was kept again")
        #expect(try drafts.fileData(of: file.id, draft: next.id) == bytes, "The next mail's file was deleted")
    }

    /// Sign-out closes the open compose model: a photo still loading then attaches nothing and keeps no draft.
    @Test func signOutStopsAPhotoStillLoading() async throws {
        let store = try ComposeFixture.store()
        let mail = MailModel(
            store: store, syncer: ScriptedSyncer(), attachments: FakeAttachmentCache(), sender: FakeMailSender(),
            drafts: .temporary())
        let compose = ComposeOpener(mail: mail).compose(nil)
        compose.to = "ada@example.com"
        let photo = HeldPhoto(FakeGmailServer.logo)
        let load = try #require(compose.attachPhotos([ComposeModel.PickedPhoto(type: .png, load: photo.load)]))

        try await mail.eraseAll()
        photo.release()
        await load.value

        #expect(compose.isClosed)
        #expect(compose.attachments.isEmpty)
        #expect(mail.drafts.load() == nil)
    }

    /// A photo that can't be loaded attaches nothing, clears its row and says so.
    @Test func aPhotoThatCantBeLoadedSaysSo() async throws {
        let model = try model()
        let photo = HeldPhoto(nil)
        let load = try #require(model.attachPhotos([ComposeModel.PickedPhoto(type: .jpeg, load: photo.load)]))
        photo.release()
        await load.value

        #expect(model.loadingPhotos.isEmpty)
        #expect(model.attachments.isEmpty)
        #expect(model.statusMessage == ComposeModel.attachFailedMessage)
    }
}

/// A cache that holds every fetch until the test releases it, then serves `bytes` by part id, or fails parts in
/// `failing` as with no connection.
final class HeldAttachmentCache: AttachmentCaching {
    private let bytes: [String: Data]
    private let failing: Set<String>
    private let state = Mutex<(released: Bool, held: [CheckedContinuation<Void, Never>])>((false, []))
    private let folder = FileManager.default.temporaryDirectory
        .appending(path: "HeldAttachmentCache-\(UUID().uuidString)", directoryHint: .isDirectory)

    init(bytes: [String: Data], failing: Set<String> = []) {
        self.bytes = bytes
        self.failing = failing
    }

    func release() {
        let held = state.withLock { state in
            state.released = true
            defer { state.held = [] }
            return state.held
        }
        for continuation in held { continuation.resume() }
    }

    func file(messageID: String, partID: String) async throws -> URL {
        await withCheckedContinuation { continuation in
            let atOnce = state.withLock { state in
                if !state.released { state.held.append(continuation) }
                return state.released
            }
            if atOnce { continuation.resume() }
        }
        if failing.contains(partID) { throw URLError(.notConnectedToInternet) }
        guard let data = bytes[partID] else { throw URLError(.fileDoesNotExist) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: "\(messageID)-\(partID)")
        try data.write(to: url)
        return url
    }

    func removeFilesOfDeletedMessages() async throws {}
    func removeAllFiles() async throws {}
}

/// A photo picker item whose load the test holds until it releases it, then answers with `data`.
final class HeldPhoto: Sendable {
    private let data: Data?
    private let state = Mutex<(released: Bool, answered: Bool, held: [CheckedContinuation<Void, Never>])>(
        (false, false, []))

    init(_ data: Data?) { self.data = data }

    /// Whether the load has answered.
    var answered: Bool { state.withLock { $0.answered } }

    func release() {
        let held = state.withLock { state in
            state.released = true
            defer { state.held = [] }
            return state.held
        }
        for continuation in held { continuation.resume() }
    }

    @Sendable func load() async -> Data? {
        await withCheckedContinuation { continuation in
            let atOnce = state.withLock { state in
                if !state.released { state.held.append(continuation) }
                return state.released
            }
            if atOnce { continuation.resume() }
        }
        state.withLock { $0.answered = true }
        return data
    }
}
