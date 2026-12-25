import PillarStore
import SwiftUI

/// A sender's avatar: a circle with their initials. It keeps its size at every text size, and is hidden from
/// accessibility, since what it stands beside names the sender.
struct AvatarView: View {
    static let size: CGFloat = 40

    /// Accessibility identifier the UI tests find it by.
    static let id = "sender-avatar"

    let sender: EmailAddress

    var body: some View {
        let avatar = InitialsAvatar(sender: sender)
        Circle()
            .fill(avatar.color)
            .frame(width: Self.size, height: Self.size)
            .overlay {
                Text(avatar.initials)
                    .font(.system(size: 16, weight: .semibold, design: .rounded))
                    .foregroundStyle(InitialsAvatar.foreground)
                    .lineLimit(1)
            }
            .accessibilityIdentifier(Self.id)
            .accessibilityHidden(true)
    }
}
