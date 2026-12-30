import ImageIO
import PillarSync
import PillarUI
import SwiftUI

/// An attachment under the compose sheet's message (PILLAR-210): a small thumbnail of an image from its kept file, or
/// its type's icon, then its name, truncated in the middle, its size or how its fetch is going, and a remove button.
/// It is mail: the thumbnail and the text are black in a bug report's screenshot (`redactedMail()`).
public struct ComposeAttachmentPreview: View {
    let filename: String
    let mimeType: String
    /// The size, or how the fetch is going (`ComposeModel.detail(of:)`).
    let detail: String
    let state: ComposeModel.AttachmentState?
    /// The kept file to make the thumbnail from, or nil to show the type's icon (`ComposeModel.thumbnailFile(of:)`).
    let thumbnailFile: URL?
    let accessibilityLabel: String
    let index: Int
    let canRemove: Bool
    let onRemove: () -> Void

    /// Accessibility identifiers the UI tests find these by.
    enum ID {
        static func attachment(_ index: Int) -> String { "compose-attachment-\(index)" }
        static func loadingPhoto(_ index: Int) -> String { "compose-loading-photo-\(index)" }
        static func removeAttachment(_ index: Int) -> String { "compose-remove-attachment-\(index)" }
    }

    public init(
        filename: String, mimeType: String, detail: String, state: ComposeModel.AttachmentState?, thumbnailFile: URL?,
        accessibilityLabel: String, index: Int, canRemove: Bool, onRemove: @escaping () -> Void
    ) {
        self.filename = filename
        self.mimeType = mimeType
        self.detail = detail
        self.state = state
        self.thumbnailFile = thumbnailFile
        self.accessibilityLabel = accessibilityLabel
        self.index = index
        self.canRemove = canRemove
        self.onRemove = onRemove
    }

    public var body: some View {
        HStack(spacing: 12) {
            HStack(spacing: 12) {
                ComposeAttachmentThumbnail(
                    file: thumbnailFile,
                    systemImage: AttachmentRow.systemImage(mimeType: mimeType, filename: filename))
                VStack(alignment: .leading, spacing: 2) {
                    Text(filename)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(detail)
                        .font(.footnote)
                        .foregroundStyle(state == .needsConnection || state == .failed ? Theme.error : .secondary)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilityLabel)
            .accessibilityIdentifier(ID.attachment(index))
            .redactedMail()
            Spacer(minLength: 0)
            if state == .fetching {
                ProgressView()
                    .accessibilityHidden(true) // the preview's label says it is downloading
            }
            Button(action: onRemove) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .disabled(!canRemove)
            .accessibilityLabel("Remove \(filename)")
            .accessibilityIdentifier(ID.removeAttachment(index))
        }
    }
}

/// A photo picked whose bytes are still loading: a photo icon with a spinner, which says why Send is off.
public struct ComposeLoadingPhotoPreview: View {
    let index: Int

    public init(index: Int) {
        self.index = index
    }

    public var body: some View {
        HStack(spacing: 12) {
            HStack(spacing: 12) {
                ComposeAttachmentThumbnail(file: nil, systemImage: "photo")
                VStack(alignment: .leading, spacing: 2) {
                    Text("Photo")
                    Text(ComposeModel.loadingPhotoDetail)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(ComposeModel.loadingPhotoLabel)
            .accessibilityIdentifier(ComposeAttachmentPreview.ID.loadingPhoto(index))
            Spacer(minLength: 0)
            ProgressView()
                .accessibilityHidden(true)
        }
    }
}

/// A preview's square: a thumbnail of `file` once it is made, off the main thread, and `systemImage` until then or
/// when there is no file or it can't be read as an image.
struct ComposeAttachmentThumbnail: View {
    let file: URL?
    let systemImage: String
    @ScaledMetric(relativeTo: .body) private var side: CGFloat = 40
    @Environment(\.displayScale) private var displayScale
    @State private var thumbnail: CGImage?

    /// `thumbnail` is one already made, which a test passes to render that state.
    init(file: URL?, systemImage: String, thumbnail: CGImage? = nil) {
        self.file = file
        self.systemImage = systemImage
        _thumbnail = State(initialValue: thumbnail)
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 6)
                .fill(Theme.surface)
            if let thumbnail {
                // Square already (`thumbnail(of:side:)`), so it fills the square without spilling past it: a filled
                // wide image was wider than the square, and so was the preview's frame for VoiceOver (PILLAR-211).
                Image(decorative: thumbnail, scale: displayScale)
                    .resizable()
            } else {
                Image(systemName: systemImage)
                    .font(.title3)
                    .foregroundStyle(.tint)
            }
        }
        .frame(width: side, height: side)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .accessibilityHidden(true)
        .task(id: file) {
            guard let file else {
                thumbnail = nil
                return
            }
            thumbnail = await Self.thumbnail(of: file, side: Int((side * displayScale).rounded(.up)))
        }
    }

    /// A square thumbnail of the image in `file`, `side` pixels a side or the image's shorter side if that is less:
    /// the middle of the image, as a filled square shows it. Made off the main thread by ImageIO straight from the
    /// file, so the full image is never decoded, at a size whose shorter side is `side`. Nil when the file can't be
    /// read as an image.
    nonisolated static func thumbnail(of file: URL, side: Int) async -> CGImage? {
        await Task.detached(priority: .userInitiated) {
            dispatchPrecondition(condition: .notOnQueue(.main))
            guard let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { return nil }
            let side = max(side, 1)
            // The longer side that makes the shorter one `side`, at most 16 times it, for a very long image.
            var longer = side
            if let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
               let width = properties[kCGImagePropertyPixelWidth] as? Int,
               let height = properties[kCGImagePropertyPixelHeight] as? Int, min(width, height) > 0 {
                let ratio = Double(max(width, height)) / Double(min(width, height))
                longer = min(Int((Double(side) * ratio).rounded(.up)), side * 16)
            }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: longer,
            ]
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
            let square = min(image.width, image.height, side)
            return image.cropping(to: CGRect(
                x: (image.width - square) / 2, y: (image.height - square) / 2, width: square, height: square))
        }.value
    }
}
