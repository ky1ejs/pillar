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
        guard state(of: row) != .fetching else { return }
        states[row.id] = .fetching
        do {
            let url = try await cache.file(
                messageID: row.messageID, partID: row.partID, filename: row.originalFilename,
                mimeType: row.mimeType)
            states[row.id] = .idle
            preview = AttachmentPreview(url: url)
        } catch is URLError, AccessTokenError.refreshUnavailable {
            // As the inbox reads a failed sync (`MailModel.message(for:)`): Gmail can't be reached.
            states[row.id] = .needsConnection
        } catch is CancellationError {
            states[row.id] = .idle
        } catch {
            states[row.id] = .failed
        }
    }

    /// What the row says under its name.
    public static func detail(of row: AttachmentRow, in state: State) -> String {
        switch state {
        case .idle: row.sizeText
        case .fetching: "\(row.sizeText), downloading…"
        case .needsConnection: "Needs a connection to download"
        case .failed: "Couldn't be downloaded"
        }
    }
}
