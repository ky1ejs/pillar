import SwiftUI

/// Pillar's colour tokens. Each is a colour set in Assets.xcassets with a light and a dark value, so views pick
/// the right one for the appearance without asking. `docs/brand/README.md` has the values and what each is for.
enum Theme {
    static let background = Color("Background")
    static let surface = Color("Surface")
    static let textPrimary = Color("TextPrimary")
    static let textSecondary = Color("TextSecondary")
    /// Links, toolbar icons and the unread dot, in brass. Also the app's accent colour (`AccentColor`), so controls
    /// take it without being told.
    static let tint = Color("AccentColor")
    /// Filled buttons: a lighter brass in both appearances, with `onTint` (Ink) labels.
    static let tintFill = Color("TintFill")
    static let onTint = Color("OnTint")
    /// Errors and destructive actions. Pillar Red, which nothing else in the interface uses, so an error stands out.
    static let error = Color("Error")

    /// Every colour set in the catalogue, by name, including those no view uses yet (`TintPressed`, `Separator`,
    /// `Flag`). A test checks the catalogue holds each one.
    static let colorSetNames = [
        "Background", "Surface", "TextPrimary", "TextSecondary", "AccentColor", "TintFill", "TintPressed", "OnTint",
        "Error", "Separator", "Flag",
    ]
}

/// The fixed brand colours the pillar box is painted in. Unlike `Theme`, these don't change with the appearance.
/// The red belongs to the mark and the icon; in the interface, red means an error (`Theme.error`).
enum Brand {
    static let pillarRed = Color(hex: 0xC41E2A)
    /// The body's edges, for the shading that makes it read as a cylinder.
    static let pillarEdge = Color(hex: 0x9A1722)
    static let capRed = Color(hex: 0x8E1520)
    static let capShadow = Color(hex: 0x6A0E17)
    static let ink = Color(hex: 0x16181D)
    static let letter = Color(hex: 0xF6F1E7)
    static let letterDim = Color(hex: 0xE9E2D4)
    static let addressLine = Color(hex: 0xD8CFBE)
    /// The black base, lifted so it shows on the dark background.
    static let baseOnDark = Color(hex: 0x3A3D45)
}

extension Color {
    /// An sRGB colour from a 0xRRGGBB literal, as the design writes it.
    init(hex: UInt32) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255,
            opacity: 1
        )
    }
}

extension EnvironmentValues {
    /// Whether Pillar's own animations run. The app turns them off under UI tests, which wait for animations to
    /// settle; Reduce Motion turns them off too (`PillarMark`).
    @Entry var pillarAnimates: Bool = true
}
