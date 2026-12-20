import Foundation
import os

/// The one mail being written, as compose keeps it on this iPhone: never in Gmail's Drafts (decision 0057). The
/// recipient fields are kept as typed, so a draft comes back exactly as it was left, invalid entries included.
struct Draft: Codable, Equatable, Sendable {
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
