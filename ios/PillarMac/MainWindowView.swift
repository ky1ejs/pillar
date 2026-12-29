import PillarUI
import SwiftUI

/// What the main window shows. There is no mail yet: only the brand mark, with the
/// app's name under it, on Pillar's background.
///
/// The background is `PillarUI`'s (decision 0126). The mark is a copy, in this target's asset catalogue, of the iPhone
/// app's `LaunchMark`, which stays in that app for its launch screen, and the accent colour is this target's own.
struct MainWindowView: View {
    var body: some View {
        ZStack {
            Theme.background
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
