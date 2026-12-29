import PillarAvatars
import PillarStore
import SwiftUI
import Testing
import UIKit
@testable import Pillar

/// The avatars' two colours that `PillarAvatars` writes out for itself are the app's and the system's.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct AvatarColoursTests {
    private static let ada = EmailAddress(name: "Ada Fernsby", address: "ada@example.com")

    @Test func theInitialsAreInTheBrandsLetterColour() throws {
        #expect(try drawn(nil, .light, .standard).count(Color(hex: 0xF6F1E7)) > 20)
    }

    /// Behind a photo with transparent parts is iOS's `systemGray5`, in each appearance.
    @Test(arguments: [ColorScheme.light, .dark], [ColorSchemeContrast.standard, .increased])
    func theGreyBehindAPhotoIsTheSystems(scheme: ColorScheme, contrast: ColorSchemeContrast) async throws {
        let contacts = HeldContacts(), photos = ContactPhotos(contacts: contacts)
        let green = Color(hex: 0x00C800)
        let shown = Task { try await avatarOnScreen(Self.ada, photos: photos) { $0.count(green) > 50 } }
        try await contacts.waitForReads(1)
        contacts.answer(TestImage.png(120, 120) { context in
            context.setFillColor(red: 0, green: 200.0 / 255, blue: 0, alpha: 1)
            context.fill(CGRect(x: 45, y: 45, width: 30, height: 30))
        })
        _ = try await shown.value

        let grey = UIColor.systemGray5.resolvedColor(with: UITraitCollection { traits in
            traits.userInterfaceStyle = scheme == .dark ? .dark : .light
            traits.accessibilityContrast = contrast == .increased ? .high : .normal
        })
        let avatar = try drawn(photos, scheme, contrast)
        #expect(avatar.count(green) > 500, "The photo doesn't show, so this can't tell")
        // The circle is 11,310 pixels, less the square in its middle and its edge.
        #expect(avatar.count(Color(uiColor: grey)) > 10_000, "\(grey)")
    }

    private func drawn(_ photos: ContactPhotos?, _ scheme: ColorScheme, _ contrast: ColorSchemeContrast) throws -> Pixels {
        let renderer = ImageRenderer(content: AvatarView(sender: Self.ada).frame(width: 40, height: 40)
            .environment(\.contactPhotos, photos).environment(\.colorScheme, scheme)
            .environment(\._colorSchemeContrast, contrast))
        renderer.scale = 3
        return try Pixels(try #require(renderer.uiImage))
    }
}
