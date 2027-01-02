import Foundation
import PillarStore
import os

/// The one mail being written, as compose keeps it on this iPhone: never in Gmail's Drafts (decision 0081). The
/// recipient fields are kept as typed, so a draft comes back exactly as it was left, invalid entries included: each
/// field's text, and since PILLAR-297 its chips one by one beside it, since the text alone can't say where a chip with
/// a space or a comma in it ends.
public struct Draft: Codable, Equatable, Sendable {
    /// What a draft started as, other than a new mail (`ReplyRules`).
    public enum Kind: String, Codable, Sendable {
        case reply, replyAll, forward
    }

    /// How a reply joins the thread it answers. Kept in the draft, so a reply refused for want of a connection still
    /// lands in its thread when it is sent later (decision 0081).
    public struct Threading: Codable, Equatable, Sendable {
        /// Gmail's id of the thread the reply is sent into.
        public var threadID: String
        /// The `Message-ID` of the mail replied to, angle brackets included.
        public var inReplyTo: String?
        /// The thread's message ids, oldest first: the original's `References`, then its `Message-ID`.
        public var references: [String]

        public init(threadID: String, inReplyTo: String? = nil, references: [String]) {
            self.threadID = threadID
            self.inReplyTo = inReplyTo
            self.references = references
        }
    }

    /// The mail's `Message-ID` is made from it (`OutgoingMail.draftID`), so every send of this draft carries the same
    /// id.
    public var id: UUID
    /// The From address picked, or nil for the account's default.
    public var from: String?
    public var to = ""
    public var cc = ""
    public var bcc = ""
    /// Each recipient field's chips, in order, the entry being typed last: the text of `to`, `cc` and `bcc` as it was
    /// split. Nil in a draft written before PILLAR-297, and in a reply or a `mailto:` link's mail, which only have the
    /// text. A reader that doesn't know these keys skips them and reads the text.
    public var toChips: [String]?
    public var ccChips: [String]?
    public var bccChips: [String]?
    /// Where in `toChips`, `ccChips` and `bccChips` the entry still being typed is, nil when there is none (PILLAR-350):
    /// it reopens as the field's entry, not a chip, so committing it runs the duplicate check. A reader that doesn't
    /// know these keys reads every entry as a chip.
    public var toEntryAt: Int?
    public var ccEntryAt: Int?
    public var bccEntryAt: Int?
    public var subject = ""
    public var body = ""
    /// A send of this draft may have reached Gmail: one is out, or was when the app was killed, or it ended with its
    /// outcome unknown (`SendError.unconfirmed`). Compose never sends this draft again. A send that fails for certain
    /// clears it.
    public var unconfirmed = false
    /// A reply or a forward, or nil for a new mail. Optional, as `threading` is, so a draft file written before
    /// replies existed still reads.
    public var kind: Kind?
    /// A reply's place in its thread; nil for a new mail and a forward, which start threads of their own.
    public var threading: Threading?
    /// The files attached, in the order they show. A file added in compose has its bytes beside the draft
    /// (`DraftStore`); a forward's attachment is a part of the original until a send fetches it.
    public var attachments: [DraftAttachment] = []

    public init(
        id: UUID, from: String? = nil, to: String = "", cc: String = "", bcc: String = "", subject: String = "",
        body: String = "", unconfirmed: Bool = false, kind: Kind? = nil, threading: Threading? = nil,
        attachments: [DraftAttachment] = [], toChips: [String]? = nil, ccChips: [String]? = nil,
        bccChips: [String]? = nil, toEntryAt: Int? = nil, ccEntryAt: Int? = nil, bccEntryAt: Int? = nil
    ) {
        self.id = id
        self.from = from
        self.to = to
        self.cc = cc
        self.bcc = bcc
        self.subject = subject
        self.body = body
        self.unconfirmed = unconfirmed
        self.kind = kind
        self.threading = threading
        self.attachments = attachments
        self.toChips = toChips
        self.ccChips = ccChips
        self.bccChips = bccChips
        self.toEntryAt = toEntryAt
        self.ccEntryAt = ccEntryAt
        self.bccEntryAt = bccEntryAt
    }

    /// Whether nothing has been written or attached in it. A From picked alone isn't worth keeping.
    public var isEmpty: Bool {
        attachments.isEmpty
            && [to, cc, bcc, subject, body].allSatisfy { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }
}

extension Draft {
    /// Reads a draft file, one written before a field existed included: `kind`, `threading`, `attachments`, the
    /// chips and the entries' places may be missing.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        from = try container.decodeIfPresent(String.self, forKey: .from)
        to = try container.decode(String.self, forKey: .to)
        cc = try container.decode(String.self, forKey: .cc)
        bcc = try container.decode(String.self, forKey: .bcc)
        toChips = try container.decodeIfPresent([String].self, forKey: .toChips)
        ccChips = try container.decodeIfPresent([String].self, forKey: .ccChips)
        bccChips = try container.decodeIfPresent([String].self, forKey: .bccChips)
        toEntryAt = try container.decodeIfPresent(Int.self, forKey: .toEntryAt)
        ccEntryAt = try container.decodeIfPresent(Int.self, forKey: .ccEntryAt)
        bccEntryAt = try container.decodeIfPresent(Int.self, forKey: .bccEntryAt)
        subject = try container.decode(String.self, forKey: .subject)
        body = try container.decode(String.self, forKey: .body)
        unconfirmed = try container.decode(Bool.self, forKey: .unconfirmed)
        kind = try container.decodeIfPresent(Kind.self, forKey: .kind)
        threading = try container.decodeIfPresent(Threading.self, forKey: .threading)
        attachments = try container.decodeIfPresent([DraftAttachment].self, forKey: .attachments) ?? []
    }
}

/// A file attached to a draft (FR-24): its name, type and size as the row shows them, and where its bytes are.
public struct DraftAttachment: Codable, Equatable, Identifiable, Sendable {
    public enum Source: Codable, Equatable, Sendable {
        /// The bytes are in a file beside the draft, named by the attachment's id (`DraftStore.fileURL(of:draft:)`).
        case file
        /// A forward's attachment: part `partID` of stored message `messageID`, whose bytes the attachment cache
        /// fetches when Send is tapped (PILLAR-D46, B: attachments are fetched on a tap, never at sync).
        case original(messageID: String, partID: String)
    }

    public var id: UUID
    /// The name the mail gives it, as typed by no one: a picked file's own name, or a forward's safe name
    /// (`AttachmentFileName.safe`).
    public var filename: String
    /// Such as `application/pdf`.
    public var mimeType: String
    /// In bytes: the file's, or the size Gmail gives the original's part.
    public var size: Int
    public var source: Source

    public init(id: UUID, filename: String, mimeType: String, size: Int, source: Source) {
        self.id = id
        self.filename = filename
        self.mimeType = mimeType
        self.size = size
        self.source = source
    }
}

/// Keeps one `Draft` in a JSON file, written whole on each change, so it survives the app being killed. Sign-out
/// deletes it with the rest of the account's mail.
///
/// The bytes of the files attached in compose are kept beside it, one file per attachment under a folder per draft:
/// `<name>-attachments/<draft id>/<attachment id>`, next to `<name>.json`. They go with the draft: a send that
/// went, Discard and sign-out remove them, and keeping another draft removes the folders of every other.
public struct DraftStore: Sendable {
    let url: URL

    public init(url: URL) {
        self.url = url
    }

    /// The folder holding every draft's attachment folder.
    var attachmentsRoot: URL {
        url.deletingLastPathComponent()
            .appending(path: url.deletingPathExtension().lastPathComponent + "-attachments", directoryHint: .isDirectory)
    }

    /// The folder of draft `draftID`'s attachment files.
    func attachmentsFolder(draft draftID: UUID) -> URL {
        attachmentsRoot.appending(path: draftID.uuidString, directoryHint: .isDirectory)
    }

    /// Where the bytes of attachment `attachmentID` of draft `draftID` are kept.
    public func fileURL(of attachmentID: UUID, draft draftID: UUID) -> URL {
        attachmentsFolder(draft: draftID).appending(path: attachmentID.uuidString, directoryHint: .notDirectory)
    }

    /// Keeps `data` as the bytes of attachment `attachmentID` of draft `draftID`.
    public func keepFile(_ data: Data, as attachmentID: UUID, draft draftID: UUID) throws {
        try makeFolder(draft: draftID)
        try data.write(
            to: fileURL(of: attachmentID, draft: draftID),
            options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    /// Copies the file at `source` in as the bytes of attachment `attachmentID` of draft `draftID`, without reading
    /// it whole into memory. Returns its size in bytes.
    public func copyFile(at source: URL, as attachmentID: UUID, draft draftID: UUID) throws -> Int {
        try makeFolder(draft: draftID)
        let destination = fileURL(of: attachmentID, draft: draftID)
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.copyItem(at: source, to: destination)
        try FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: destination.path)
        let size = try FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? Int
        return size ?? 0
    }

    /// The bytes kept for attachment `attachmentID` of draft `draftID`.
    public func fileData(of attachmentID: UUID, draft draftID: UUID) throws -> Data {
        try Data(contentsOf: fileURL(of: attachmentID, draft: draftID))
    }

    /// Removes the bytes kept for attachment `attachmentID` of draft `draftID`.
    public func removeFile(of attachmentID: UUID, draft draftID: UUID) {
        try? FileManager.default.removeItem(at: fileURL(of: attachmentID, draft: draftID))
    }

    /// Where the app keeps its draft: `Application Support/Pillar/Draft.json`, beside the store.
    public static func defaultURL() throws -> URL {
        let folder = try FileManager.default
            .url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appending(path: "Pillar", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        return folder.appending(path: "Draft.json", directoryHint: .notDirectory)
    }

    /// The kept draft, or nil when there is none or its file can't be read.
    func load() -> Draft? {
        try? readDraft()
    }

    /// The draft to offer, taking a durable Gmail result into account if Compose was interrupted.
    public func load(in store: MailStore) -> Draft? {
        guard var draft = load() else { return nil }
        switch try? store.outgoingOutcome(draftID: draft.id) {
        case .delivered, .queued, .replayRefused, .deliveredFromAnother: return nil
        case .refused: draft.unconfirmed = false
        case .pending: draft.unconfirmed = true
        case nil: break
        }
        return draft
    }

    /// Retries local cleanup on launch and when a draft goes away. An unreadable draft file may still
    /// need its result, so only a confirmed missing file permits cleanup without a draft ID.
    public func recoverOutgoingSends(in store: MailStore) {
        do {
            if let draft = try readDraft() {
                switch try store.outgoingOutcome(draftID: draft.id) {
                case .delivered, .queued, .replayRefused, .deliveredFromAnother:
                    delete(id: draft.id)
                case .pending, .refused, nil:
                    break
                }
            }
            try store.removeSettledOutgoingSends(keeping: try readDraft()?.id)
        } catch {
            Logger(subsystem: "dev.kylejs.pillar", category: "compose").error("couldn't finish outgoing cleanup")
        }
    }

    private func readDraft() throws -> Draft? {
        do {
            return try JSONDecoder().decode(Draft.self, from: Data(contentsOf: url))
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
    }

    /// Replaces the kept draft with `draft`, or deletes it when `draft` is empty. The attachment files of any other
    /// draft go with the draft they belonged to.
    public func save(_ draft: Draft) {
        guard !draft.isEmpty else { return delete() }
        do {
            try JSONEncoder().encode(draft)
                .write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            Logger(subsystem: "dev.kylejs.pillar", category: "compose")
                .error("couldn't keep the draft: \(logDescription(of: error), privacy: .public)")
        }
        let folders = (try? FileManager.default.contentsOfDirectory(
            at: attachmentsRoot, includingPropertiesForKeys: nil)) ?? []
        for folder in folders where folder.lastPathComponent != draft.id.uuidString {
            try? FileManager.default.removeItem(at: folder)
        }
    }

    /// Deletes the kept draft and every attachment file.
    public func delete() {
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.removeItem(at: attachmentsRoot)
    }

    /// Deletes draft `id`'s attachment files, and the kept draft only when it is the one `id` names, so a compose
    /// sheet clears its own draft and never another mail kept beside it.
    public func delete(id: UUID) {
        try? FileManager.default.removeItem(at: attachmentsFolder(draft: id))
        if let folders = try? FileManager.default.contentsOfDirectory(atPath: attachmentsRoot.path), folders.isEmpty {
            try? FileManager.default.removeItem(at: attachmentsRoot)
        }
        guard load()?.id == id else { return }
        try? FileManager.default.removeItem(at: url)
    }

    /// An explicit discard also forgets any unresolved send for this draft.
    public func discard(id: UUID, in store: MailStore) throws {
        try store.deleteOutgoingSend(draftID: id)
        delete(id: id)
    }

    private func makeFolder(draft draftID: UUID) throws {
        try FileManager.default.createDirectory(
            at: attachmentsFolder(draft: draftID), withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
    }
}

#if DEBUG
extension DraftStore {
    /// Debug builds only, for tests and previews: a draft file of its own in the temporary folder, so models made
    /// side by side don't share one.
    public static func temporary() -> DraftStore {
        DraftStore(url: FileManager.default.temporaryDirectory.appending(path: "PillarDraft-\(UUID()).json"))
    }
}
#endif
