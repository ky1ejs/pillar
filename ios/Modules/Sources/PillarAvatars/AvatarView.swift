import CoreGraphics
import PillarStore
import SwiftUI

/// What an avatar shows: a contact's photo, or else the logo the company publishes, or else its website's icon, or else
/// initials (decisions 0106, 0108 and 0135).
enum AvatarPicture: Equatable {
    case photo(CGImage)
    case logo(CGImage)
    case icon(CGImage)
    case initials

    init(photo: CGImage?, logo: CGImage? = nil, icon: CGImage?) {
        self = if let photo { .photo(photo) } else if let logo { .logo(logo) } else if let icon { .icon(icon) } else { .initials }
    }
}

/// A sender's or recipient's avatar: a circle with the photo of the iPhone contact who has their address, or else the logo
/// their company publishes (decision 0135), or else its website's icon, or else their initials, 40 points across, or
/// smaller where it is offered less room. It is hidden from accessibility, since what it stands beside names the person.
public struct AvatarView: View {
    nonisolated public static let size: CGFloat = 40

    /// Accessibility identifiers the UI tests find it by: with initials, with a contact's photo, with a company's
    /// logo, and with a domain icon.
    static let id = "sender-avatar"
    static let photoID = "sender-contact-photo"
    static let logoID = "sender-company-logo"
    static let iconID = "sender-domain-icon"

    private let sender: EmailAddress
    /// The verdict on the message the avatar stands beside. Only a pass shows the company's logo or icon, so a
    /// forged address doesn't (decision 0106).
    private let verdict: DMARCVerdict
    /// Whether `sender` is an address the user may write to, not one a message claims to be from. There is no message
    /// and so no verdict: the icon is the one of the domain the mail would go to (decision 0136).
    private let isRecipient: Bool
    /// The circle's size where it is offered the room.
    private let diameter: CGFloat

    @Environment(\.contactPhotos) private var photos
    /// The photo the last lookup found, with its address, since a row can come to show another sender. It stays while
    /// it is looked up again, after a change in Contacts for one, and goes if there is none any more.
    @State private var found: (address: String, photo: CGImage)?

    @Environment(\.domainIcons) private var icons
    /// The company's picture as it was read from disk, with its domain, for the same reason. It is read under a photo
    /// too, so it is there when the photo goes.
    @State private var loaded: (domain: String, logo: CGImage?, icon: CGImage?)?

    public init(
        sender: EmailAddress, verdict: DMARCVerdict = .unknown, isRecipient: Bool = false, diameter: CGFloat = Self.size
    ) {
        self.sender = sender
        self.verdict = verdict
        self.isRecipient = isRecipient
        self.diameter = diameter
    }

    private var photo: CGImage? {
        guard let photos, photos.access.canRead else { return nil }
        if let found, found.address == sender.address { return found.photo }
        let photo = photos.photoInMemory(for: sender.address)
        // A picture drawn from memory can go before the first look, which then finds none and changes no state: only this has it
        // drawn again. With no picture there is nothing to go, and the look tells of one that lands. Unlike
        // `withObservationTracking`'s, SwiftUI drops what `body` observes when the avatar goes.
        if photo != nil { _ = photos.version }
        return photo
    }

    private var domain: String? { isRecipient || verdict == .pass ? sender.domain : nil }

    private var company: (logo: CGImage?, icon: CGImage?)? {
        guard let domain else { return nil }
        if let loaded, loaded.domain == domain { return (loaded.logo, loaded.icon) }
        let logo = icons?.logoInMemory(for: domain), icon = icons?.iconInMemory(for: domain)
        if logo != nil || icon != nil { _ = icons?.version } // As in `photo`.
        return (logo, icon)
    }

    public var body: some View {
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
        // Each starts again when the row shows another sender, and looks again when its source says that something changed. After
        // four changes of the sender in a frame, which no screen makes, one can stay cancelled until the next sender. In a
        // `.background` with an `.id` instead, both started twice as the avatar appeared, and again as a photo came or went.
        .task(id: [AnyHashable(sender.address), AnyHashable(photos.map(ObjectIdentifier.init))]) { await loadPhoto() }
        .task(id: [AnyHashable(domain), AnyHashable(icons.map(ObjectIdentifier.init))]) { await loadCompany() }
    }

    /// Looks the contact's photo up now, and again after each change of Contacts or the access to it, until cancelled.
    private func loadPhoto() async {
        guard let photos else {
            found = nil
            return
        }
        let address = sender.address
        await photos.changes.look {
            let version = photos.version
            let photo = await photos.photo(for: address)
            // After a change meanwhile, no photo may only mean that the lookup was dropped. The next look tells.
            guard !Task.isCancelled, photos.version == version else { return }
            found = photo.map { (address, $0) }
        }
    }

    /// Reads the company's picture from disk now, and again after each one that lands there or goes, until cancelled.
    private func loadCompany() async {
        guard let domain, let icons else {
            loaded = nil
            return
        }
        await icons.changes.look {
            let logo = await icons.logo(for: domain)
            let icon = logo == nil ? await icons.icon(for: domain) : nil
            guard !Task.isCancelled else { return }
            loaded = logo != nil || icon != nil ? (domain, logo, icon) : nil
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
    private func photoCircle(_ photo: CGImage) -> some View {
        Circle()
            .fill(PhotoBacking())
            .overlay { Image(decorative: photo, scale: 1).resizable().scaledToFill() }
            .clipShape(Circle())
    }

    /// White in both appearances, since sites draw their icons for a light page. The edge keeps a white icon's circle
    /// in view on a white row. A logo is square, so it fills the circle.
    private func companyCircle(_ picture: CGImage) -> some View {
        Circle()
            .fill(.white)
            .overlay { Image(decorative: picture, scale: 1).resizable().scaledToFit() }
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

/// The grey behind a photo with transparent parts: iOS's `systemGray5`, which macOS has no colour for.
struct PhotoBacking: ShapeStyle {
    func resolve(in environment: EnvironmentValues) -> Color {
        switch (environment.colorScheme, environment.colorSchemeContrast) {
        case (.dark, .increased): Color(hex: 0x363638)
        case (.dark, _): Color(hex: 0x2C2C2E)
        case (_, .increased): Color(hex: 0xD8D8DC)
        default: Color(hex: 0xE5E5EA)
        }
    }
}

/// Lines of text with an avatar to their right, as tall as the lines alone. Below the default text size, an inbox
/// row's sender and subject lines are shorter than the avatar, so it shrinks to their height.
public struct AvatarBesideLines: Layout {
    private static let spacing: CGFloat = 8

    public init() {}

    /// `subviews` are the lines, then the avatar.
    public func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let avatar = avatarSize(subviews) + Self.spacing
        let lines = subviews[0].sizeThatFits(ProposedViewSize(width: proposal.width.map { max(0, $0 - avatar) }, height: nil))
        return CGSize(width: lines.width + avatar, height: lines.height)
    }

    public func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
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
