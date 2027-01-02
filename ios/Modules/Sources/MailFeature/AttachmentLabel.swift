import PillarSync
import SwiftUI

/// An attachment's row under its message (FR-27): an icon for its type, its name, and its size or what became of its
/// download. Whoever shows it adds what a tap or a click does.
public struct AttachmentLabel: View {
    let row: AttachmentRow
    let state: AttachmentOpener.State

    public init(row: AttachmentRow, state: AttachmentOpener.State) {
        self.row = row
        self.state = state
    }

    public var body: some View {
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
