import Observation
import PillarUI
import SwiftUI
import Testing
import UIKit
@testable import Pillar

/// `redactedMail()` marks nothing unless a `MailRedactor` is in the environment (`PillarUI`), so the iPhone app has to
/// install Bugger's, and has to reach every view that shows mail: the checks that it does, and fails when it doesn't.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct MailRedactionInstallTests {
    @Test func theAppStopsWhenNoRedactionIsInstalled() {
        var failures: [String] = []
        requireMailRedaction(nil) { failures.append($0) }
        #expect(failures.count == 1)
        requireMailRedaction(.bugger) { failures.append($0) }
        #expect(failures.count == 1, "An installed redactor stops the app")
    }

    /// A view below the modifier `PillarApp` applies finds a redactor in its environment. That `PillarApp` applies it
    /// is checked by `RootView` and `scripts/check-ios-launch`, which fail without one.
    @Test func installsMailRedactionReachesTheViewsBelowIt() async throws {
        let probe = Probe()
        let screen = try Screen(Reader(probe: probe).installsMailRedaction())
        defer { screen.close() }
        try await probe.waitForRead()
        #expect(probe.redactor != nil)
    }

    /// A sheet SwiftUI presents (compose, Settings, the snooze picker and an attachment's preview are sheets) gets its
    /// presenter's environment, so the root's install reaches it. A window of its own doesn't: it gets none.
    @Test func aSheetSeesTheRootsInstallButAWindowOfItsOwnDoesNot() async throws {
        let sheet = Probe()
        let host = Probe()
        let state = SheetState()
        let screen = try Screen(
            SheetHost(state: state, probe: sheet).installsMailRedaction())
        let bare = try Screen(Reader(probe: host))
        defer {
            screen.close()
            bare.close()
        }
        state.isPresented = true
        try await sheet.waitForRead()
        #expect(sheet.redactor != nil, "The sheet doesn't get the root's redactor")
        try await host.waitForRead()
        #expect(host.redactor == nil, "A window of its own got the root's redactor")
    }
}

@MainActor
@Observable
private final class Probe {
    var redactor: MailRedactor?
    var hasRead = false

    func waitForRead() async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while !hasRead, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(hasRead, "The probe never drew")
    }
}

@MainActor
@Observable
private final class SheetState {
    var isPresented = false
}

private struct Reader: View {
    let probe: Probe
    @Environment(\.mailRedactor) private var redactor

    var body: some View {
        Color.clear.onAppear {
            probe.redactor = redactor
            probe.hasRead = true
        }
    }
}

private struct SheetHost: View {
    @Bindable var state: SheetState
    let probe: Probe

    var body: some View {
        Color.clear.sheet(isPresented: $state.isPresented) { Reader(probe: probe) }
    }
}

@MainActor
private final class Screen {
    let window: UIWindow

    init(_ view: some View) throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: view)
        window.isHidden = false
    }

    func close() {
        window.isHidden = true
        window.rootViewController = nil
    }
}
