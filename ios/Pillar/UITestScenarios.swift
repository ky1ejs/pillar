#if DEBUG
import CoreFoundation
import Observation
import SwiftUI
import UIKit

/// Debug builds only, and only when launched with `--pillar-ui-tests` beside `--pillar-fake-auth=<mode>`: lets the
/// UI tests run every case in one launch of the app. A launch takes most of a UI test's time on CI, so the tests
/// switch the fakes in the running app instead of relaunching it.
///
/// A test posts the Darwin notification `scenarioPrefix + "<auth mode>.<service mode>"` (the modes
/// `AppEnvironment` documents; `ok` is the service that takes every code). The app then builds a fresh sign-in on
/// those fakes, as a launch with `--pillar-fake-auth=<auth mode> --pillar-fake-service=<service mode>` would, and
/// starts its views afresh. The element `labelID` then reads `"<auth mode>.<service mode> <generation>"`, where the
/// generation counts the switches since launch, so a test can wait for its own switch.
///
/// With the flag, the app turns animations off too (`PillarApp`): the tests wait for each one to finish, and none
/// is under test.
@MainActor
@Observable
final class UITestScenarios {
    static let argument = "--pillar-ui-tests"
    static let scenarioPrefix = "dev.kylejs.pillar.ui-tests.scenario."
    static let labelID = "ui-test-scenario"

    static let authModes = [
        "signed-out", "signed-in", "signed-in-expired", "link-other-account", "offline", "sign-in-fails",
        "not-configured",
    ]
    static let serviceModes = ["ok", "unreachable", "refuses"]

    /// What `labelID` reads: the scenario and the switches since launch.
    private(set) var label: String
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private let onSwitch: @MainActor (_ arguments: [String]) async -> Void

    /// Starts listening when `arguments` ask for it; nil otherwise. `onSwitch` gets the launch arguments the
    /// scenario stands for.
    static func listen(
        arguments: [String],
        onSwitch: @escaping @MainActor (_ arguments: [String]) async -> Void
    ) -> UITestScenarios? {
        guard arguments.contains(argument),
              let auth = AppEnvironment.value(of: AppEnvironment.fakeAuthArgument, in: arguments)
        else { return nil }
        let service = AppEnvironment.value(of: AppEnvironment.fakeServiceArgument, in: arguments) ?? "ok"
        let scenarios = UITestScenarios(label: "\(auth).\(service) 0", onSwitch: onSwitch)
        scenarios.observe()
        return scenarios
    }

    private init(label: String, onSwitch: @escaping @MainActor (_ arguments: [String]) async -> Void) {
        self.label = label
        self.onSwitch = onSwitch
    }

    /// The launch arguments a scenario name stands for, or nil for a name it doesn't know.
    static func arguments(for scenario: String) -> [String]? {
        let parts = scenario.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2, authModes.contains(parts[0]), serviceModes.contains(parts[1]) else { return nil }
        return [argument, AppEnvironment.fakeAuthArgument + parts[0], AppEnvironment.fakeServiceArgument + parts[1]]
    }

    static var scenarios: [String] {
        authModes.flatMap { auth in serviceModes.map { "\(auth).\($0)" } }
    }

    /// Switches to the scenario `name` stands for, and changes `label` only once `onSwitch` is done: the old
    /// sign-in has finished its sign-out and the new one is in place.
    func receive(_ name: String) async {
        guard name.hasPrefix(Self.scenarioPrefix) else { return }
        let scenario = String(name.dropFirst(Self.scenarioPrefix.count))
        guard let arguments = Self.arguments(for: scenario) else { return }
        await onSwitch(arguments)
        generation += 1
        label = "\(scenario) \(generation)"
    }

    /// The app's listener lives as long as the app; one a unit test builds stops listening when it is freed.
    deinit {
        CFNotificationCenterRemoveEveryObserver(
            CFNotificationCenterGetDarwinNotifyCenter(), Unmanaged.passUnretained(self).toOpaque()
        )
    }

    /// Darwin notifications carry no payload, so the app listens for one name per scenario.
    private func observe() {
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        let observer = Unmanaged.passUnretained(self).toOpaque()
        for scenario in Self.scenarios {
            CFNotificationCenterAddObserver(
                center,
                observer,
                { _, observer, name, _, _ in
                    guard let observer, let name else { return }
                    let scenarios = Unmanaged<UITestScenarios>.fromOpaque(observer).takeUnretainedValue()
                    let received = name.rawValue as String
                    Task { @MainActor in await scenarios.receive(received) }
                },
                (Self.scenarioPrefix + scenario) as CFString,
                nil,
                .deliverImmediately
            )
        }
    }
}

/// The element the UI tests read the current scenario from. Too small and faint to see, but in the
/// accessibility tree.
struct UITestScenarioLabel: View {
    let scenarios: UITestScenarios

    var body: some View {
        Text(scenarios.label)
            .font(.system(size: 1))
            .foregroundStyle(.clear)
            .allowsHitTesting(false)
            .accessibilityIdentifier(UITestScenarios.labelID)
    }
}
#endif
