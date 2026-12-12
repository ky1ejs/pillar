import Testing
@testable import Pillar

@MainActor
struct RootViewTests {
    @Test func rootViewHasAStableAccessibilityIdentifier() {
        // The UI tests find the root view by this identifier, so changing it breaks them.
        #expect(RootView.accessibilityIdentifier == "root-view")
    }

    @Test func rootViewBuildsItsBody() {
        _ = RootView().body
        #expect(RootView.title == "Pillar")
    }
}
