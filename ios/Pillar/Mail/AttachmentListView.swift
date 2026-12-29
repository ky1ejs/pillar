import MailFeature
import PillarSync
import QuickLook
import SwiftUI
import UIKit

/// A message's attachments under its body (FR-27), one row each with its name, size and an icon for its type. A tap
/// opens it (`AttachmentOpener`). Shows nothing for a message with none. Its message's redaction covers it.
struct AttachmentListView: View {
    let rows: [AttachmentRow]
    let opener: AttachmentOpener

    /// Accessibility identifiers the UI tests find these by.
    enum ID {
        static func row(_ row: AttachmentRow) -> String { "attachment-\(row.messageID)-\(row.partID)" }
    }

    var body: some View {
        if !rows.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(rows) { row in
                    Button {
                        Task { await opener.open(row) }
                    } label: {
                        label(row, state: opener.state(of: row))
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier(ID.row(row))
                }
            }
            .padding(.top, 8)
        }
    }

    private func label(_ row: AttachmentRow, state: AttachmentOpener.State) -> some View {
        HStack(spacing: 12) {
            Image(systemName: row.systemImage)
                .font(.title2)
                .foregroundStyle(.tint)
                .frame(width: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text(row.filename)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(AttachmentOpener.detail(of: row, in: state))
                    .font(.footnote)
                    .foregroundStyle(state == .needsConnection || state == .failed ? .red : .secondary)
            }
            Spacer(minLength: 0)
            if state == .fetching {
                ProgressView()
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 8))
        .contentShape(.rect)
    }
}

/// Quick Look on one file, in a navigation bar of its own with a Done button, for a sheet. Quick Look titles it with
/// the file's name.
struct QuickLookPreview: UIViewControllerRepresentable {
    let url: URL
    let onDone: () -> Void

    /// The accessibility identifier the UI tests find the preview by.
    static let id = "attachment-preview"

    func makeCoordinator() -> Coordinator { Coordinator(url: url) }

    func makeUIViewController(context: Context) -> UINavigationController {
        let preview = QLPreviewController()
        preview.dataSource = context.coordinator
        let done = UIBarButtonItem(systemItem: .done, primaryAction: UIAction { _ in context.coordinator.onDone?() })
        preview.navigationItem.leftBarButtonItem = done
        context.coordinator.onDone = onDone
        let navigation = UINavigationController(rootViewController: preview)
        navigation.view.accessibilityIdentifier = Self.id
        return navigation
    }

    func updateUIViewController(_ navigation: UINavigationController, context: Context) {
        context.coordinator.onDone = onDone
        if context.coordinator.url != url {
            context.coordinator.url = url
            (navigation.viewControllers.first as? QLPreviewController)?.reloadData()
        }
    }

    @MainActor
    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        var url: URL
        var onDone: (() -> Void)?

        init(url: URL) {
            self.url = url
        }

        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }

        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> any QLPreviewItem {
            url as NSURL
        }
    }
}
