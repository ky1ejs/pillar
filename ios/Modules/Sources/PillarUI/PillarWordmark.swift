import SwiftUI

/// The "Pillar" wordmark, a template image: it takes the colour of `foregroundStyle`. At its own size, or scaled to
/// `height` with its proportions kept.
public struct PillarWordmark: View {
    var height: CGFloat?

    public init(height: CGFloat? = nil) {
        self.height = height
    }

    public var body: some View {
        let image = Image("Wordmark", bundle: .module).renderingMode(.template)
        if let height {
            image.resizable().scaledToFit().frame(height: height)
        } else {
            image
        }
    }
}
