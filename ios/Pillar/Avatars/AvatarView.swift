import PillarStore
import SwiftUI

/// A sender's avatar: a circle with the photo of the iPhone contact who has their address, or their initials where
/// there is none, 40 points across, or smaller where it is offered less room. It is hidden from accessibility, since
/// what it stands beside names the sender.
struct AvatarView: View {
    nonisolated static let size: CGFloat = 40

    /// Accessibility identifiers the UI tests find it by: with initials, and with a contact's photo.
    static let id = "sender-avatar"
    static let photoID = "sender-contact-photo"

    let sender: EmailAddress

    @Environment(\.contactPhotos) private var photos
    /// The photo the last lookup found, with its address, since a row can come to show another sender. It stays while
    /// it is looked up again, after a change in Contacts for one, and goes if there is none any more.
    @State private var found: (address: String, photo: UIImage)?

    private var photo: UIImage? {
        guard let photos, photos.access.canRead else { return nil }
        return found?.address == sender.address ? found?.photo : photos.photoInMemory(for: sender.address)
    }

    var body: some View {
        let photo = photo
        Group {
            if let photo { photoCircle(photo) } else { initialsCircle }
        }
        .frame(maxWidth: Self.size, maxHeight: Self.size)
        .accessibilityIdentifier(photo == nil ? Self.id : Self.photoID)
        .accessibilityHidden(true)
        // Looks again when the row shows another sender, or when Contacts or the access to it changes.
        .task(id: "\(sender.address) \(photos?.version ?? 0)") {
            let address = sender.address
            let photo = await photos?.photo(for: address)
            guard !Task.isCancelled else { return }
            found = photo.map { (address, $0) }
        }
    }

    /// Fills the circle, cropped to it. The grey shows through a photo with transparent parts.
    private func photoCircle(_ photo: UIImage) -> some View {
        Circle()
            .fill(Color(.systemGray5))
            .overlay { Image(uiImage: photo).resizable().scaledToFill() }
            .clipShape(Circle())
    }

    private var initialsCircle: some View {
        let avatar = InitialsAvatar(sender: sender)
        return Circle()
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
