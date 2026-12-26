import PillarStore
import SwiftUI

/// A sender's avatar: a circle with their initials, 40 points across, or smaller where it is offered less room. It is
/// hidden from accessibility, since what it stands beside names the sender.
struct AvatarView: View {
    nonisolated static let size: CGFloat = 40

    /// Accessibility identifier the UI tests find it by.
    static let id = "sender-avatar"

    let sender: EmailAddress

    var body: some View {
        let avatar = InitialsAvatar(sender: sender)
        Circle()
            .fill(avatar.color)
            .overlay {
                GeometryReader { circle in
                    Text(avatar.initials)
                        .font(.system(size: circle.size.width * 0.4, weight: .semibold, design: .rounded))
                        .foregroundStyle(InitialsAvatar.foreground)
                        .lineLimit(1)
                        .frame(width: circle.size.width, height: circle.size.height)
                }
            }
            .frame(maxWidth: Self.size, maxHeight: Self.size)
            .accessibilityIdentifier(Self.id)
            .accessibilityHidden(true)
    }
}

/// Lines of text with an avatar to their right, as tall as the lines alone. Below the default text size, an inbox
/// row's sender and subject lines are shorter than the avatar, so it shrinks to their height.
struct AvatarBesideLines: Layout {
    private static let spacing: CGFloat = 8

    /// `subviews` are the lines, then the avatar.
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let avatar = avatarSize(subviews) + Self.spacing
        let lines = subviews[0].sizeThatFits(ProposedViewSize(width: proposal.width.map { max(0, $0 - avatar) }, height: nil))
        return CGSize(width: lines.width + avatar, height: lines.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let avatar = avatarSize(subviews)
        subviews[0].place(
            at: bounds.origin, proposal: ProposedViewSize(width: bounds.width - avatar - Self.spacing, height: bounds.height))
        subviews[1].place(
            at: CGPoint(x: bounds.maxX, y: bounds.minY), anchor: .topTrailing,
            proposal: ProposedViewSize(width: avatar, height: avatar))
    }

    /// None of the lines wraps, so their height is the same at any width.
    private func avatarSize(_ subviews: Subviews) -> CGFloat {
        min(AvatarView.size, subviews[0].sizeThatFits(.unspecified).height)
    }
}
