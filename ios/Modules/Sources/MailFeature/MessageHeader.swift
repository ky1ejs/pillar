import PillarAvatars
import PillarStore
import PillarSync
import SwiftUI

/// A message's header: its sender's name, date, address and To and Cc lines, with the sender's avatar at the leading
/// edge, beside them.
public struct MessageHeader: View {
    let message: Message

    public init(message: Message) {
        self.message = message
    }

    public var body: some View {
        HStack(alignment: .top, spacing: 12) {
            AvatarView(sender: message.headers.from, verdict: message.dmarcVerdict)
                .frame(width: AvatarView.size, height: AvatarView.size)
            lines
        }
    }

    /// The header's text, beside the avatar.
    private var lines: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(message.headers.from.displayName).font(.headline)
                Spacer()
                Text(message.internalDate.formatted(date: .abbreviated, time: .shortened))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Group {
                if message.headers.from.displayName != message.headers.from.address {
                    Text(message.headers.from.address)
                }
                if !message.headers.to.isEmpty {
                    Text("To: \(MessageText.names(message.headers.to))")
                }
                if !message.headers.cc.isEmpty {
                    Text("Cc: \(MessageText.names(message.headers.cc))")
                }
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
    }
}
