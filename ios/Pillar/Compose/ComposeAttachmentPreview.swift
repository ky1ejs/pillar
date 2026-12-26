import ImageIO
import SwiftUI

/// An attachment under the compose sheet's message (PILLAR-210): a small thumbnail of an image from its kept file, or
/// its type's icon, then its name, truncated in the middle, its size or how its fetch is going, and a remove button.
/// It is mail: the thumbnail and the text are black in a bug report's screenshot (`redactedMail()`).
struct ComposeAttachmentPreview: View {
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

    var body: some View {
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
            .accessibilityIdentifier(ComposeView.ID.attachment(index))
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
            .accessibilityIdentifier(ComposeView.ID.removeAttachment(index))
        }
    }
}

/// A photo picked whose bytes are still loading: a photo icon with a spinner, which says why Send is off.
struct ComposeLoadingPhotoPreview: View {
    let index: Int

    var body: some View {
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
            .accessibilityIdentifier(ComposeView.ID.loadingPhoto(index))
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
                Image(decorative: thumbnail, scale: displayScale)
                    .resizable()
                    .scaledToFill()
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
            thumbnail = await Self.thumbnail(of: file, maxPixelSize: Int((side * displayScale).rounded(.up)))
        }
    }

    /// A thumbnail of the image in `file`, no larger than `maxPixelSize` on its longer side, made off the main thread
    /// by ImageIO straight from the file, so the full image is never decoded. Nil when the file can't be read as one.
    nonisolated static func thumbnail(of file: URL, maxPixelSize: Int) async -> CGImage? {
        await Task.detached(priority: .userInitiated) {
            dispatchPrecondition(condition: .notOnQueue(.main))
            guard let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { return nil }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: max(maxPixelSize, 1),
            ]
            return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        }.value
    }
}
