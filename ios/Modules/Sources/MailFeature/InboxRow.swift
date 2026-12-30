import PillarAvatars
import PillarStore
import PillarSync
import SwiftUI

/// One inbox row: senders, message count, date, avatar, subject and snippet, bold with a dot when unread. The avatar
/// is beside the sender and subject lines only, so the snippet keeps the row's full width. It is content only: whoever
/// shows it adds what a tap, a click or a swipe does, and marks it with `redactedMail()`.
public struct InboxRow: View {
    let thread: InboxThread
    /// Increased where a Mac list draws the row selected, on the accent colour.
    @Environment(\.backgroundProminence) private var backgroundProminence

    public init(thread: InboxThread) {
        self.thread = thread
    }

    public var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Circle()
                .fill(dot)
                .frame(width: 8, height: 8)
                .padding(.top, 6)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                AvatarBesideLines {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(thread.senderNames.joined(separator: ", "))
                                .fontWeight(thread.isUnread ? .semibold : .regular)
                                .lineLimit(1)
                            if thread.messageCount > 1 {
                                Text("\(thread.messageCount)")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.4)
                            }
                            Spacer()
                            // One line at any text size: beside the avatar a large date would wrap and add height.
                            Text(MessageText.listDate(thread.lastMessageDate))
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.4)
                        }
                        Text(thread.subject.isEmpty ? "(no subject)" : thread.subject)
                            .font(.subheadline)
                            .fontWeight(thread.isUnread ? .semibold : .regular)
                            .lineLimit(1)
                    }
                    AvatarView(sender: thread.avatarSender, verdict: thread.avatarVerdict)
                }
                Text(HTMLText.decodeEntities(thread.snippet))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(thread.isUnread ? "Unread" : "")
    }

    private var dot: Color {
        guard thread.isUnread else { return .clear }
        return backgroundProminence == .increased ? .white : .accentColor
    }
}
