import Foundation
import Observation
import PillarStore
import PillarSync
import UniformTypeIdentifiers

/// One attachment of a message as its list shows it (FR-27): its safe filename, a readable size and an icon for
/// its type.
struct AttachmentRow: Identifiable, Hashable, Sendable {
    let messageID: String
    let partID: String
    /// The name the mail gave it, made safe (`AttachmentFileName.safe`): what the row and Quick Look show.
    let filename: String
    /// The filename as the mail gave it, which the cache makes safe again when it names the file.
    let originalFilename: String?
    let mimeType: String
    /// In bytes, as Gmail reports it.
    let size: Int

    /// Message id and part id: a part id is unique only within its message.
    var id: [String] { [messageID, partID] }

    /// The size as the Files app writes it, such as "12 KB".
    var sizeText: String { ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file) }

    /// An SF Symbol for the attachment's type: by its MIME type, or by its name's extension when the MIME type
    /// says nothing, such as `application/octet-stream`.
    var systemImage: String { Self.systemImage(mimeType: mimeType, filename: filename) }

    /// The SF Symbol `systemImage` describes, for any file by its MIME type and name, such as one attached in compose.
    static func systemImage(mimeType: String, filename: String) -> String {
        let declared = UTType(mimeType: mimeType).flatMap { $0.isDynamic || $0 == .data ? nil : $0 }
        guard let type = declared ?? UTType(filenameExtension: (filename as NSString).pathExtension) else {
            return "doc"
        }
        let symbols: [(UTType, String)] = [
            (.image, "photo"), (.pdf, "doc.richtext"), (.movie, "film"), (.audio, "waveform"),
            (.archive, "doc.zipper"), (.spreadsheet, "tablecells"), (.presentation, "rectangle.on.rectangle"),
            (.calendarEvent, "calendar"), (.vCard, "person.crop.rectangle"), (.text, "doc.text"),
        ]
        return symbols.first { type.conforms(to: $0.0) }?.1 ?? "doc"
    }

    /// The attachments of a message with these parts, in the message's order: every part that has bytes to open
    /// and isn't the body (a plain or HTML text part with no filename and no attachment id, as `MessageText.body`
    /// reads it) or an inline image whose type the message establishes (decisions 0053 and 0076). A
    /// message with none has an empty list.
    static func rows(messageID: String, parts: [MessagePart]) -> [AttachmentRow] {
        let inline = Set(InlineImages.shownInline(in: parts).compactMap { part -> String? in
            guard let mimeType = InlineImages.imageMIMEType(of: part),
                  MailImages.confirmsType(of: part, mimeType: mimeType, bytes: part.inlineData)
            else { return nil }
            return part.partID
        })
        // Compare only bytes Gmail supplied in the message. A separately fetched invite stays a row.
        let namedInvites = Set(parts.compactMap { part -> Data? in
            guard let filename = part.filename, !filename.isEmpty else { return nil }
            switch part.mimeType.lowercased() {
            case "text/calendar", "application/ics": return part.inlineData
            case "application/octet-stream" where (filename as NSString).pathExtension.lowercased() == "ics":
                return part.inlineData
            default: return nil
            }
        })
        return parts.filter { part in
            let isBodyText = ["text/plain", "text/html"].contains(part.mimeType.lowercased())
                && part.filename == nil && part.attachmentID == nil
            let hasBytes = part.attachmentID != nil || part.inlineData != nil
            let duplicatesNamedInvite = part.mimeType.lowercased() == "text/calendar"
                && part.filename == nil && part.attachmentID == nil && part.inlineData.map(namedInvites.contains) == true
            return hasBytes && !isBodyText && !inline.contains(part.partID) && !duplicatesNamedInvite
        }.map { part in
            AttachmentRow(
                messageID: messageID, partID: part.partID,
                filename: AttachmentFileName.safe(part.filename, mimeType: part.mimeType),
                originalFilename: part.filename, mimeType: part.mimeType, size: part.size)
        }
    }
}

/// A file for Quick Look to show, while its sheet is up.
struct AttachmentPreview: Identifiable, Equatable {
    let url: URL
    var id: URL { url }
}

/// Opens a thread's attachments (FR-27): a tap fetches the bytes through the attachment cache only if they aren't
/// on disk, then shows the file in Quick Look under its own name. Nothing is fetched before a tap (PILLAR-D46, B).
@Observable @MainActor
final class AttachmentOpener {
    enum State: Equatable {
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
    var preview: AttachmentPreview?

    init(cache: any AttachmentCaching) {
        self.cache = cache
    }

    func state(of row: AttachmentRow) -> State { states[row.id] ?? .idle }

    /// Fetches the row's bytes if they aren't on disk, then shows them. A tap on a row already fetching does nothing.
    func open(_ row: AttachmentRow) async {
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
    static func detail(of row: AttachmentRow, in state: State) -> String {
        switch state {
        case .idle: row.sizeText
        case .fetching: "\(row.sizeText), downloading…"
        case .needsConnection: "Needs a connection to download"
        case .failed: "Couldn't be downloaded"
        }
    }
}
