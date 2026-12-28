import SwiftUI

/// What the main window shows. There is no mail yet: only the brand mark, with the
/// app's name under it, on Pillar's background.
///
/// The mark and the colours are copies, in this target's asset catalogue, of the iPhone app's `LaunchMark`,
/// `Background` and `AccentColor`. The `PillarUI` module replaces them once it holds the brand (decision 0126).
struct MainWindowView: View {
    var body: some View {
        ZStack {
            Color("Background")
                .ignoresSafeArea()
            Image("Mark")
                .resizable()
                .scaledToFit()
                .frame(height: 160)
                .accessibilityLabel("Pillar")
        }
        .frame(minWidth: 640, minHeight: 400)
    }
}

#if DEBUG
#Preview {
    MainWindowView()
}
#endif
