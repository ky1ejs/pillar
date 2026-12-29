import SwiftUI

extension Color {
    /// An sRGB colour from a 0xRRGGBB literal, for the made-up pictures and colours these tests draw and look for.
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
