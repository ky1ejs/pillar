import SwiftUI

/// The app's root screen. A placeholder until the inbox exists.
struct RootView: View {
    /// The accessibility identifier UI tests find the root view by.
    static let accessibilityIdentifier = "root-view"

    static let title = "Pillar"

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "tray")
                .font(.system(size: 48))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(Self.title)
                .font(.largeTitle.bold())
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(Self.accessibilityIdentifier)
    }
}

#Preview {
    RootView()
}
