import Foundation
import Observation
import PillarSync

/// A file for Quick Look to show, while its sheet is up.
public struct AttachmentPreview: Identifiable, Equatable, Sendable {
    public let url: URL
    public var id: URL { url }
}

/// Opens a thread's attachments (FR-27): a tap fetches the bytes through the attachment cache only if they aren't
/// on disk, then shows the file in Quick Look under its own name. Nothing is fetched before a tap (PILLAR-D46, B).
@Observable @MainActor
public final class AttachmentOpener {
    public enum State: Equatable, Sendable {
        /// Not opened, or opened and shown.
        case idle
        /// Its bytes are being fetched.
        case fetching
        /// Its bytes aren't on the phone and Gmail can't be reached.
        case needsConnection
        /// The fetch failed for another reason, such as Gmail no longer having it.
        case failed
        /// It was fetched, and the place chosen for it could not be written.
        case notSaved
    }

    let cache: any AttachmentCaching
    private(set) var states: [AttachmentRow.ID: State] = [:]
    /// The file Quick Look shows, while it is up.
    public var preview: AttachmentPreview?

    init(cache: any AttachmentCaching) {
        self.cache = cache
    }

    public func state(of row: AttachmentRow) -> State { states[row.id] ?? .idle }

    /// Fetches the row's bytes if they aren't on disk, then shows them. A tap on a row already fetching does nothing.
    public func open(_ row: AttachmentRow) async {
        let url = await fetched(row) {
            try await cache.file(
                messageID: row.messageID, partID: row.partID, filename: row.originalFilename,
                mimeType: row.mimeType)
        }
        guard let url else { return }
        Self.markAsFromMail(url)
        preview = AttachmentPreview(url: url)
    }

    /// Fetches the row's bytes if they aren't on disk, asks where to save them, and writes them there. The bytes come first,
    /// so nobody chooses a place for a file that then never comes. `askWhere` gets the attachment's safe name, and gives nil
    /// when the user cancels.
    public func save(_ row: AttachmentRow, askWhere: @MainActor (String) async -> URL?) async {
        let bytes = await fetched(row) { try await cache.contents(messageID: row.messageID, partID: row.partID) }
        guard let bytes, let place = await askWhere(row.filename) else { return }
        do {
            // Off the main actor: the place can be a slow disk.
            try await Task.detached {
                try bytes.write(to: place, options: .atomic)
                Self.markAsFromMail(place)
            }.value
        } catch {
            states[row.id] = .notSaved
        }
    }

    /// Marks a file as Apple Mail marks an attachment, so that Gatekeeper checks it if it is a program. Quick Look offers to
    /// open what it shows in another app. Where the mark can't be written, such as on a disk that keeps none, the system's own
    /// for what a sandboxed app writes is all there is.
    private nonisolated static func markAsFromMail(_ file: URL) {
        #if os(macOS)
        var file = file
        var values = URLResourceValues()
        values.quarantineProperties = [kLSQuarantineTypeKey as String: kLSQuarantineTypeEmailAttachment as String]
        try? file.setResourceValues(values)
        #endif
    }

    /// What `fetch` gives, with the row's state as it goes. Nil when it fails, or the row is already fetching.
    private func fetched<Bytes>(_ row: AttachmentRow, by fetch: () async throws -> Bytes) async -> Bytes? {
        guard state(of: row) != .fetching else { return nil }
        states[row.id] = .fetching
        do {
            let bytes = try await fetch()
            states[row.id] = .idle
            return bytes
        } catch is URLError, AccessTokenError.refreshUnavailable {
            // As the inbox reads a failed sync (`MailModel.message(for:)`): Gmail can't be reached.
            states[row.id] = .needsConnection
        } catch is CancellationError {
            states[row.id] = .idle
        } catch {
            states[row.id] = .failed
        }
        return nil
    }

    /// What the row says under its name.
    static func detail(of row: AttachmentRow, in state: State) -> String {
        switch state {
        case .idle: row.sizeText
        case .fetching: "\(row.sizeText), downloading…"
        case .needsConnection: "Needs a connection to download"
        case .failed: "Couldn't be downloaded"
        case .notSaved: "Couldn't be saved there"
        }
    }
}
