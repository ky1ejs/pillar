import PillarStore
import SwiftUI

/// What an avatar shows: a contact's photo, or else the logo the company publishes, or else its website's icon, or else
/// initials (decisions 0106, 0108 and 0135).
enum AvatarPicture: Equatable {
    case photo(UIImage)
    case logo(UIImage)
    case icon(UIImage)
    case initials

    init(photo: UIImage?, logo: UIImage? = nil, icon: UIImage?) {
        self = if let photo { .photo(photo) } else if let logo { .logo(logo) } else if let icon { .icon(icon) } else { .initials }
    }
}

/// A sender's or recipient's avatar: a circle with the photo of the iPhone contact who has their address, or else the logo
/// their company publishes (decision 0135), or else its website's icon, or else their initials, 40 points across, or
/// smaller where it is offered less room. It is hidden from accessibility, since what it stands beside names the person.
struct AvatarView: View {
    nonisolated static let size: CGFloat = 40

    /// Accessibility identifiers the UI tests find it by: with initials, with a contact's photo, with a company's
    /// logo, and with a domain icon.
    static let id = "sender-avatar"
    static let photoID = "sender-contact-photo"
    static let logoID = "sender-company-logo"
    static let iconID = "sender-domain-icon"

    let sender: EmailAddress
    /// The verdict on the message the avatar stands beside. Only a pass shows the company's logo or icon, so a
    /// forged address doesn't (decision 0106).
    var verdict = DMARCVerdict.unknown
    /// Whether `sender` is an address the user may write to, not one a message claims to be from. There is no message
    /// and so no verdict: the icon is the one of the domain the mail would go to (decision 0136).
    var isRecipient = false
    /// The circle's size where it is offered the room.
    var diameter = Self.size

    @Environment(\.contactPhotos) private var photos
    /// The photo the last lookup found, with its address, since a row can come to show another sender. It stays while
    /// it is looked up again, after a change in Contacts for one, and goes if there is none any more.
    @State private var found: (address: String, photo: UIImage)?

    @Environment(\.domainIcons) private var icons
    /// The company's picture as it was read from disk, with its domain, for the same reason. It is read under a photo
    /// too, so it is there when the photo goes.
    @State private var loaded: (domain: String, logo: UIImage?, icon: UIImage?)?

    private var photo: UIImage? {
        guard let photos, photos.access.canRead else { return nil }
        return found?.address == sender.address ? found?.photo : photos.photoInMemory(for: sender.address)
    }

    private var domain: String? { isRecipient || verdict == .pass ? sender.domain : nil }

    private var company: (logo: UIImage?, icon: UIImage?)? {
        guard let domain else { return nil }
        if let loaded, loaded.domain == domain { return (loaded.logo, loaded.icon) }
        return (icons?.logoInMemory(for: domain), icons?.iconInMemory(for: domain))
    }

    var body: some View {
        let company = company, picture = AvatarPicture(photo: photo, logo: company?.logo, icon: company?.icon)
        Group {
            switch picture {
            case .photo(let photo): photoCircle(photo)
            case .logo(let picture), .icon(let picture): companyCircle(picture)
            case .initials: initialsCircle
            }
        }
        .frame(maxWidth: diameter, maxHeight: diameter)
        .accessibilityIdentifier(Self.id(of: picture))
        .accessibilityHidden(true)
        // Looks again when the row shows another sender, or when Contacts or the access to it changes.
        .task(id: "\(sender.address) \(photos?.version ?? 0)") {
            let address = sender.address
            let photo = await photos?.photo(for: address)
            guard !Task.isCancelled else { return }
            found = photo.map { (address, $0) }
        }
        // Looks again when the row shows another sender, or a logo or icon lands on disk or goes.
        .task(id: "\(domain ?? "") \(icons?.version ?? 0)") {
            let domain = domain
            var logo: UIImage?, icon: UIImage?
            if let domain, let icons {
                logo = await icons.logo(for: domain)
                if logo == nil { icon = await icons.icon(for: domain) }
            }
            guard !Task.isCancelled else { return }
            loaded = if let domain, logo != nil || icon != nil { (domain, logo, icon) } else { nil }
        }
    }

    private static func id(of picture: AvatarPicture) -> String {
        switch picture {
        case .photo: photoID
        case .logo: logoID
        case .icon: iconID
        case .initials: id
        }
    }

    /// Fills the circle, cropped to it. The grey shows through a photo with transparent parts.
    private func photoCircle(_ photo: UIImage) -> some View {
        Circle()
            .fill(Color(.systemGray5))
            .overlay { Image(uiImage: photo).resizable().scaledToFill() }
            .clipShape(Circle())
    }

    /// White in both appearances, since sites draw their icons for a light page. The edge keeps a white icon's circle
    /// in view on a white row. A logo is square, so it fills the circle.
    private func companyCircle(_ picture: UIImage) -> some View {
        Circle()
            .fill(.white)
            .overlay { Image(uiImage: picture).resizable().scaledToFit() }
            .clipShape(Circle())
            .overlay { Circle().strokeBorder(.black.opacity(0.12), lineWidth: 0.5) }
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
