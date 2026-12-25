import PillarStore
import SwiftUI
import Testing
import UIKit
@testable import Pillar

@MainActor
struct InitialsAvatarTests {
    @Test(arguments: [
        ("Ada Fernsby", "AF"),
        ("ada fernsby", "AF"),
        ("Ada Maria de Fernsby", "AF"),
        ("  Ada \t Fernsby ", "AF"),
        ("Émile Ørsted", "ÉØ"),
        ("Billing", "B"),
        ("7 Bridges", "7B"),
        ("ßam", "S"),
        // A later word that starts with no letter or digit is passed over.
        ("Ada Fernsby 🌷", "AF"),
        ("Ada (Garden Club)", "AC"),
        ("Ada 🌷", "A"),
        // No name, or one that starts with no letter or digit: the address.
        ("", "Z"),
        ("   ", "Z"),
        ("🌷 Ada Fernsby", "Z"),
        ("🅰️ Team", "Z"),
        ("1️⃣ Deals", "Z"),
        ("\"Ada\" Fernsby", "Z"),
        ("(Ada)", "Z"),
    ])
    func initials(name: String, expected: String) {
        #expect(InitialsAvatar(sender: EmailAddress(name: name, address: "zoe@example.com")).initials == expected)
    }

    @Test func theAddresssFirstLetterSkipsPunctuation() {
        #expect(InitialsAvatar(sender: EmailAddress(address: "_ops@example.com")).initials == "O")
        #expect(InitialsAvatar(sender: EmailAddress(address: "")).initials == "?")
    }

    /// Pinned: a sender's colour must not change between launches, devices or releases.
    @Test(arguments: [("ada@example.com", 8), ("bruno@example.com", 0), ("cleo@example.com", 1)])
    func theColourIsFixedByTheAddressInAnyCase(address: String, index: Int) {
        #expect(InitialsAvatar(sender: EmailAddress(name: "Ada", address: address)).colorIndex == index)
        #expect(InitialsAvatar(sender: EmailAddress(address: address.uppercased())).colorIndex == index)
    }

    @Test(arguments: [UIUserInterfaceStyle.light, .dark])
    func theInitialsAreReadableOnEveryColour(style: UIUserInterfaceStyle) throws {
        #expect(InitialsAvatar.palette.count >= 8)
        #expect(Set(InitialsAvatar.palette).count == InitialsAvatar.palette.count)
        let text = try luminance(InitialsAvatar.foreground, style)
        for (index, color) in InitialsAvatar.palette.enumerated() {
            let circle = try luminance(color, style)
            let contrast = (max(text, circle) + 0.05) / (min(text, circle) + 0.05)
            #expect(contrast >= 4.5, "Colour \(index) has a contrast of \(contrast)")
        }
    }

    /// WCAG's relative luminance.
    private func luminance(_ color: Color, _ style: UIUserInterfaceStyle) throws -> Double {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        let resolved = UIColor(color).resolvedColor(with: UITraitCollection(userInterfaceStyle: style))
        try #require(resolved.getRed(&red, green: &green, blue: &blue, alpha: &alpha))
        #expect(alpha == 1)
        func linear(_ value: CGFloat) -> Double {
            value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
    }
}
