import SwiftUI

/// The splash: the launch screen's pillar box and wordmark in the same place, with a letter posted into the box.
/// The launch screen (`UILaunchScreen` in Info.plist, image `LaunchMark`) is a still of this, so the hand-over
/// doesn't jump. `LaunchMark.svg` is drawn at these sizes: change them together.
public struct SplashView: View {
    static let markHeight: CGFloat = 96
    static let gap: CGFloat = 20
    public static let accessibilityIdentifier = "splash-view"

    /// When the letter loop started; `RootView` times the splash's exit by the same moment.
    var start = Date.now

    public init(start: Date = .now) {
        self.start = start
    }

    public var body: some View {
        ZStack {
            Theme.background
            VStack(spacing: Self.gap) {
                PillarMark(height: Self.markHeight, posting: true, start: start)
                PillarWordmark()
                    .foregroundStyle(Theme.textPrimary)
            }
        }
        // The launch image is centred on the whole screen, safe areas included.
        .ignoresSafeArea()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Pillar")
        .accessibilityIdentifier(Self.accessibilityIdentifier)
    }
}

#if DEBUG
#Preview("Light") {
    SplashView()
}

#Preview("Dark") {
    SplashView()
        .preferredColorScheme(.dark)
}
#endif
