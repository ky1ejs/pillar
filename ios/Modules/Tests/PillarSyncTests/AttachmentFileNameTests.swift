import Foundation
import PillarStore
import Testing
@testable import PillarSync

/// FR-27 (PILLAR-125): a filename from a mail names a file only once made safe, and the named file stays inside
/// the cache's folder.
@Suite(.timeLimit(.minutes(10)))
struct AttachmentFileNameTests {
    /// FR-27: path separators and leading dots are stripped, so no name reaches outside its folder or hides itself.
    @Test(arguments: [
        ("../../x", "text/plain", "x.txt"),
        ("../../etc/passwd", "application/octet-stream", "etcpasswd"),
        ("..\\..\\boot.ini", "application/octet-stream", "boot.ini"),
        ("a/b/c.pdf", "application/pdf", "abc.pdf"),
        ("Folder:report.pdf", "application/pdf", "Folderreport.pdf"),
        (".hidden.png", "image/png", "hidden.png"),
        ("...", "application/pdf", "Attachment.pdf"),
        (" . . /..", "application/octet-stream", "Attachment"),
        ("..", "application/octet-stream", "Attachment"),
        ("  agenda.pdf  ", "application/pdf", "agenda.pdf"),
        (".\u{301}x.pdf", "application/pdf", "\u{301}x.pdf"),
    ])
    func separatorsAndLeadingDotsAreStripped(name: String, mimeType: String, safe: String) {
        let result = AttachmentFileName.safe(name, mimeType: mimeType)
        #expect(result == safe)
        #expect(!result.contains("/") && !result.contains("\\") && result.unicodeScalars.first != ".")
    }

    /// FR-27: an empty name, or none, gets a name of its own, with its type's extension where Gmail gives a type.
    @Test func anEmptyNameGetsTheFallback() {
        #expect(AttachmentFileName.safe("", mimeType: "image/png") == "Attachment.png")
        #expect(AttachmentFileName.safe(nil, mimeType: "application/pdf") == "Attachment.pdf")
        #expect(AttachmentFileName.safe("", mimeType: "application/octet-stream") == "Attachment")
        #expect(AttachmentFileName.safe("\u{0}\u{7}\n", mimeType: "application/x-made-up") == "Attachment")
    }

    /// FR-27: a name can't pose as another type. Invisible direction overrides and control characters are
    /// stripped, and a name whose extension isn't of the part's type gets the type's own, so the file opens as the
    /// type Gmail gives it. A generic type keeps the name's extension, and a matching one is left alone.
    @Test func aNameCantPoseAsAnotherType() {
        #expect(AttachmentFileName.safe("invoice\u{202E}fdp.exe", mimeType: "application/octet-stream")
                == "invoicefdp.exe")
        #expect(AttachmentFileName.safe("page\u{200B}.html", mimeType: "application/pdf") == "page.html.pdf")
        #expect(AttachmentFileName.safe("photo.pdf", mimeType: "image/png") == "photo.pdf.png")
        #expect(AttachmentFileName.safe("notes", mimeType: "text/plain") == "notes.txt")
        #expect(AttachmentFileName.safe("Photo.JPG", mimeType: "image/jpeg") == "Photo.JPG")
        #expect(AttachmentFileName.safe("agenda.pdf", mimeType: "application/pdf") == "agenda.pdf")
        #expect(AttachmentFileName.safe("archive.zip", mimeType: "application/octet-stream") == "archive.zip")
        #expect(AttachmentFileName.safe("tab\tname.txt", mimeType: "text/plain") == "tabname.txt")
        #expect(AttachmentFileName.safe("👨\u{200D}👩.pdf", mimeType: "application/pdf") == "👨\u{200D}👩.pdf")
        #expect(AttachmentFileName.safe("می\u{200C}خواهم.pdf", mimeType: "application/pdf") == "می\u{200C}خواهم.pdf")
    }

    /// A very long name is cut short before its extension, below the file system's 255-byte limit.
    @Test func aLongNameIsCutBeforeItsExtension() {
        let long = String(repeating: "é", count: 300) + ".pdf"
        let safe = AttachmentFileName.safe(long, mimeType: "application/pdf")
        #expect(safe.utf8.count <= AttachmentFileName.maxBytes)
        #expect(safe.hasSuffix("é.pdf"))
    }

    /// FR-27: a name that is one long grapheme cluster keeps a stem: it is never just its extension, or empty.
    @Test(arguments: [Self.marks, Self.selectors, Self.selectors + ".pdf"])
    func oneLongClusterKeepsAStem(name: String) {
        let safe = AttachmentFileName.safe(name, mimeType: "application/octet-stream")
        #expect(safe.utf8.count <= AttachmentFileName.maxBytes && safe.unicodeScalars.first == "a")
        #expect(!(safe as NSString).deletingPathExtension.isEmpty)
    }

    /// One Character each: a letter with 300 combining marks (APFS takes 31 in a row), or 300 variation selectors.
    static let marks = "a" + String(repeating: "\u{301}", count: 300)
    static let selectors = "a" + String(repeating: "\u{FE0F}", count: 300)

    static let decomposingMarks = [
        "a" + String(repeating: "\u{0F73}", count: 16),
        "a" + String(repeating: "\u{0344}", count: 16),
        "a\u{1E09}" + String(repeating: "\u{0301}", count: 30),
    ]

    /// FR-27: the file a part is opened by is the cache's own file linked under the part's safe name, in a folder
    /// beside it inside the cache's folder, whatever the mail named it. A second request fetches nothing, and
    /// sign-out's cleanup removes it.
    @Test(arguments: ["../../x", "", "/etc/passwd", ".profile", Self.marks, Self.selectors, ".\u{301}x.pdf"] + Self.decomposingMarks)
    func theNamedFileStaysInsideTheCachesFolder(name: String) async throws {
        let gmail = FakeGmail()
        let pdf = Data("%PDF-1.4 made-up agenda".utf8)
        gmail.add("m1", thread: "t1", minutes: 1, attachments: [FakeGmail.Attachment(
            partID: "3", mimeType: "application/pdf", filename: name, disposition: "attachment", bytes: pdf)])
        let store = try MailStore.inMemory()
        try await SyncEngine(client: gmail.client(), store: store).sync()
        let folder = FileManager.default.temporaryDirectory.appending(path: "AttachmentFileName-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = try AttachmentCaches.live(store: store, client: gmail.client(), folder: folder)
        gmail.clearCalls()

        let stored = try #require(try store.bodyPart(messageID: "m1", partID: "3"))
        let file = try await cache.file(
            messageID: "m1", partID: "3", filename: stored.filename, mimeType: stored.mimeType)
        // Paths as components, with no trailing slash, `..` or symlink left to tell them apart.
        func components(_ url: URL) -> [String] { url.standardizedFileURL.resolvingSymlinksInPath().pathComponents }
        let root = components(folder)
        let path = components(file)
        #expect(Array(path.prefix(root.count)) == root, "\(path) is outside \(root)")
        #expect(path.dropFirst(root.count) == ["m1", "3.named", file.lastPathComponent])
        #expect(file.lastPathComponent == AttachmentFileName.safe(stored.filename, mimeType: stored.mimeType))
        #expect(file.pathExtension == "pdf")
        #expect(!file.deletingPathExtension().lastPathComponent.isEmpty)
        #expect(file.lastPathComponent.unicodeScalars.first != ".")
        #expect(try Data(contentsOf: file) == pdf)

        #expect(try await cache.file(
            messageID: "m1", partID: "3", filename: stored.filename, mimeType: stored.mimeType) == file)
        #expect(gmail.calls.map(\.path).filter { $0.contains("/attachments/") }.count == 1)

        try await cache.removeAllFiles()
        #expect(!FileManager.default.fileExists(atPath: file.path(percentEncoded: false)))
    }
}
