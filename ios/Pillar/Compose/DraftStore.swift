import Foundation
import os

/// The one mail being written, as compose keeps it on this iPhone: never in Gmail's Drafts (decision 0057). The
/// recipient fields are kept as typed, so a draft comes back exactly as it was left, invalid entries included.
struct Draft: Codable, Equatable, Sendable {
    /// What a draft started as, other than a new mail (`ReplyRules`).
    enum Kind: String, Codable, Sendable {
        case reply, replyAll, forward
    }

    /// How a reply joins the thread it answers. Kept in the draft, so a reply refused for want of a connection still
    /// lands in its thread when it is sent later (decision 0057).
    struct Threading: Codable, Equatable, Sendable {
        /// Gmail's id of the thread the reply is sent into.
        var threadID: String
        /// The `Message-ID` of the mail replied to, angle brackets included.
        var inReplyTo: String?
        /// The thread's message ids, oldest first: the original's `References`, then its `Message-ID`.
        var references: [String]
    }

    /// The mail's `Message-ID` is made from it (`OutgoingMail.draftID`), so every send of this draft carries the same
    /// id.
    var id: UUID
    /// The From address picked, or nil for the account's default.
    var from: String?
    var to = ""
    var cc = ""
    var bcc = ""
    var subject = ""
    var body = ""
    /// A send of this draft may have reached Gmail: one is out, or was when the app was killed, or it ended with its
    /// outcome unknown (`SendError.unconfirmed`). Compose never sends this draft again. A send that fails for certain
    /// clears it.
    var unconfirmed = false
    /// A reply or a forward, or nil for a new mail. Optional, as `threading` is, so a draft file written before
    /// replies existed still reads.
    var kind: Kind?
    /// A reply's place in its thread; nil for a new mail and a forward, which start threads of their own.
    var threading: Threading?

    /// Whether nothing has been written in it. A From picked alone isn't worth keeping.
    var isEmpty: Bool {
        [to, cc, bcc, subject, body].allSatisfy { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }
}

/// Keeps one `Draft` in a JSON file, written whole on each change, so it survives the app being killed. Sign-out
/// deletes it with the rest of the account's mail.
struct DraftStore: Sendable {
    let url: URL

    /// Where the app keeps its draft: `Application Support/Pillar/Draft.json`, beside the store.
    static func defaultURL() throws -> URL {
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
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Draft.self, from: data)
    }

    /// Replaces the kept draft with `draft`, or deletes it when `draft` is empty.
    func save(_ draft: Draft) {
        guard !draft.isEmpty else { return delete() }
        do {
            try JSONEncoder().encode(draft)
                .write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            Logger(subsystem: "dev.kylejs.pillar", category: "compose")
                .error("couldn't keep the draft: \(String(describing: error), privacy: .public)")
        }
    }

    func delete() {
        try? FileManager.default.removeItem(at: url)
    }

    /// Deletes the kept draft only when it is the one `id` names, so a compose sheet clears its own draft and never
    /// another mail kept beside it.
    func delete(id: UUID) {
        guard load()?.id == id else { return }
        delete()
    }
}

#if DEBUG
extension DraftStore {
    /// Debug builds only, for tests and previews: a draft file of its own in the temporary folder, so models made
    /// side by side don't share one.
    static func temporary() -> DraftStore {
        DraftStore(url: FileManager.default.temporaryDirectory.appending(path: "PillarDraft-\(UUID()).json"))
    }
}
#endif
