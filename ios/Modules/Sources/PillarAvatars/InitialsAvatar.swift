import PillarStore
import SwiftUI

/// What stands for a sender with no picture: initials from the name, on a colour picked by the address.
struct InitialsAvatar: Equatable {
    let initials: String
    /// Where the colour is in `palette`.
    let colorIndex: Int

    var color: Color { Self.palette[colorIndex] }

    init(sender: EmailAddress) {
        initials = Self.initials(of: sender)
        colorIndex = Self.colorIndex(for: sender.address)
    }

    // MARK: Initials

    /// The first letters of the name's first and last word, or one letter for a name of one word. A name that is
    /// empty, or starts with something else than a letter or a digit, gives the first letter of the address. A later
    /// word that starts with neither, such as an emoji or a bracketed team, isn't a word here.
    private static func initials(of sender: EmailAddress) -> String {
        let words = sender.name.split(whereSeparator: \.isWhitespace)
        guard let first = words.first?.first, isInitial(first) else {
            return sender.address.first(where: isInitial).map(uppercased) ?? "?"
        }
        guard let last = words.dropFirst().last(where: { $0.first.map(isInitial) ?? false })?.first else {
            return uppercased(first)
        }
        return uppercased(first) + uppercased(last)
    }

    /// Judged by the Unicode category, since `isLetter` holds for the emoji 🅰 and `isNumber` for a keycap.
    private static func isInitial(_ character: Character) -> Bool {
        let scalars = character.unicodeScalars
        guard let first = scalars.first, !scalars.contains("\u{20E3}") else { return false }
        return switch first.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter, .decimalNumber: true
        default: false
        }
    }

    /// One character still: `ß` uppercases to two.
    private static func uppercased(_ character: Character) -> String {
        String(character.uppercased().prefix(1))
    }

    // MARK: Colour

    /// The initials' colour, in both appearances: the brand's letter colour (`Brand.letter` in the app).
    static let foreground = Color(hex: 0xF6F1E7)

    /// The circles' colours, the same in both appearances. `foreground` has a contrast of at least 4.5 to 1 on each,
    /// which a test checks. None is a red: in the interface, red means an error (`Theme.error`). Changing the order
    /// or the count changes senders' colours.
    static let palette = [
        Color(hex: 0x3F5E8C), // blue
        Color(hex: 0x1F6F6B), // teal
        Color(hex: 0x4F6B2E), // moss
        Color(hex: 0x7A4470), // plum
        Color(hex: 0x5450A0), // indigo
        Color(hex: 0x7D5F22), // brass
        Color(hex: 0x2F6B47), // green
        Color(hex: 0x4A5F6E), // slate
        Color(hex: 0x8F3F63), // berry
        Color(hex: 0x8A4B24), // copper
    ]

    /// The 64-bit FNV-1a hash of the lowercased address, so a sender keeps one colour on every launch and device.
    /// `Hasher` is seeded afresh in each process.
    private static func colorIndex(for address: String) -> Int {
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        for byte in address.lowercased().utf8 {
            hash = (hash ^ UInt64(byte)) &* 0x100_0000_01B3
        }
        return Int(hash % UInt64(palette.count))
    }
}

extension Color {
    /// An sRGB colour from a 0xRRGGBB literal.
    init(hex: UInt32) {
        self.init(
            .sRGB, red: Double(hex >> 16 & 0xFF) / 255, green: Double(hex >> 8 & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }
}
