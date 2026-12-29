#if DEBUG
import Bugger
import CoreFoundation
import Observation
import PillarAvatars
import PillarSync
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
/// The mail starts over too, as at a launch: the fake Gmail serves `fixture` and the store is emptied. A name can
/// add a fake Gmail mode (`FakeGmailServer`), `"<auth>.<service>.<gmail mode>"`, as `--pillar-fake-gmail=<mode>`
/// would, and then `.keep-store`, as `--pillar-keep-store` would: the store stays as the last scenario left it.
///
/// The notification `releaseName` lets the fake Gmail's held answers go (`FakeGmailServer.releaseHeldAnswers()`), and
/// `quitName` ends the app, as XCTest's `terminate()` would but without its wait, for a test that times a cold launch.
/// `pasteName` pastes the pasteboard into the recipient field that has the cursor (`RecipientKeyHandler.pasteForUITests()`).
///
/// With the flag, the app turns animations off too (`PillarApp`): the tests wait for each one to finish, and none
/// is under test.
@MainActor
@Observable
final class UITestScenarios {
    static let argument = "--pillar-ui-tests"
    static let scenarioPrefix = "dev.kylejs.pillar.ui-tests.scenario."
    static let labelID = "ui-test-scenario"
    static let releaseName = "dev.kylejs.pillar.ui-tests.release-gmail"
    static let reportName = "dev.kylejs.pillar.ui-tests.report"
    static let reportRequested = Notification.Name(reportName)
    static let quitName = "dev.kylejs.pillar.ui-tests.quit"
    static let pasteName = "dev.kylejs.pillar.ui-tests.paste"
    static let keepStore = "keep-store"

    static let authModes = [
        "signed-out", "signed-in", "signed-in-expired", "link-other-account", "offline", "restore-hangs",
        "gmail-scope-missing", "sign-in-fails", "not-configured",
    ]
    static let serviceModes = ["ok", "unreachable", "refuses"]
    static let gmailModes = FakeGmailServer.Mode.allCases.map(\.rawValue)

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
        var scenario = "\(auth).\(service)"
        let keeps = arguments.contains(AppEnvironment.keepStoreArgument)
        if let gmail = AppEnvironment.value(of: AppEnvironment.fakeGmailArgument, in: arguments) ?? (keeps ? "fixture" : nil) {
            scenario += ".\(gmail)" + (keeps ? ".\(keepStore)" : "")
        }
        let scenarios = UITestScenarios(label: "\(scenario) 0", onSwitch: onSwitch)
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
        guard (2...4).contains(parts.count), authModes.contains(parts[0]), serviceModes.contains(parts[1]) else {
            return nil
        }
        var arguments = [
            argument, AppEnvironment.fakeAuthArgument + parts[0], AppEnvironment.fakeServiceArgument + parts[1],
        ]
        if parts.count > 2 {
            guard gmailModes.contains(parts[2]) else { return nil }
            arguments.append(AppEnvironment.fakeGmailArgument + parts[2])
        }
        if parts.count > 3 {
            guard parts[3] == keepStore else { return nil }
            arguments.append(AppEnvironment.keepStoreArgument)
        }
        return arguments
    }

    /// Every name the app listens for: each auth and service mode, alone, with a fake Gmail mode, and with that
    /// mode on the kept store.
    static var scenarios: [String] {
        authModes.flatMap { auth in
            serviceModes.flatMap { service in
                let base = "\(auth).\(service)"
                return [base] + gmailModes.flatMap { ["\(base).\($0)", "\(base).\($0).\(keepStore)"] }
            }
        }
    }

    /// Switches to the scenario `name` stands for, and changes `label` only once `onSwitch` is done: the old
    /// sign-in has finished its sign-out and the new one is in place.
    func receive(_ name: String) async {
        if name == Self.releaseName {
            FakeGmailServer.releaseHeldAnswers()
            return
        }
        if name == Self.reportName {
            NotificationCenter.default.post(name: Self.reportRequested, object: nil)
            return
        }
        if name == Self.quitName { exit(0) }
        if name == Self.pasteName {
            await RecipientKeyHandler.pasteForUITests()
            return
        }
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
        for name in Self.scenarios.map({ Self.scenarioPrefix + $0 }) + [Self.releaseName, Self.quitName, Self.reportName, Self.pasteName] {
            CFNotificationCenterAddObserver(
                center,
                observer,
                { _, observer, name, _, _ in
                    guard let observer, let name else { return }
                    let scenarios = Unmanaged<UITestScenarios>.fromOpaque(observer).takeUnretainedValue()
                    let received = name.rawValue as String
                    Task { @MainActor in await scenarios.receive(received) }
                },
                name as CFString,
                nil,
                .deliverImmediately
            )
        }
    }
}

/// Opens Bugger in place so the test can capture a focused field without touching it.
struct UITestReportTrigger: View {
    @Environment(\.buggerReport) private var report

    var body: some View {
        Color.clear.onReceive(NotificationCenter.default.publisher(for: UITestScenarios.reportRequested)) { _ in
            report?()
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
/// The element the UI tests read the fake Gmail's sends from: its label is `sent=<count>`, the mails `messages.send`
/// took since the scenario began (`FakeGmailServer.received`), and its value `<thread> <raw in base64>` for the last
/// of them (`FakeGmailServer.lastSent`), or empty, for a test to parse. Read every quarter second, since the server
/// isn't observable.
struct FakeGmailSentLabel: View {
    static let id = "fake-gmail-sent"

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.25)) { _ in
            Text("sent=\(FakeGmailServer.received.count)")
                .font(.system(size: 1))
                .foregroundStyle(.clear)
                .allowsHitTesting(false)
                .accessibilityIdentifier(Self.id)
                .accessibilityValue(FakeGmailServer.lastSent.map { "\($0.thread) \($0.raw.base64EncodedString())" } ?? "")
        }
    }
}

/// The element the UI tests read the fake Gmail's attachment fetches from: its label is `attachments=` and the
/// message id of each `messages.attachments.get` request since the scenario began, in order, joined by commas
/// (`FakeGmailServer.attachmentRequests`). The fixture mode answers a request as it arrives, so a test that sees one
/// here knows its bytes are on their way to the cache. Read every quarter second, since the server isn't observable.
struct FakeGmailAttachmentsLabel: View {
    static let id = "fake-gmail-attachments"

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.25)) { _ in
            Text("attachments=" + FakeGmailServer.attachmentRequests.joined(separator: ","))
                .font(.system(size: 1))
                .foregroundStyle(.clear)
                .allowsHitTesting(false)
                .accessibilityIdentifier(Self.id)
        }
    }
}

/// The element the UI tests read the requests for companies' icons from: its label is `icons=` and each URL asked for
/// since launch, in order, joined by spaces (`FakeDomainIconTransport.requests`). Read every quarter second, since the
/// transport isn't observable.
struct FakeIconRequestsLabel: View {
    static let id = "fake-icon-requests"

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.25)) { _ in
            Text("icons=" + FakeDomainIconTransport.requests.joined(separator: " "))
                .font(.system(size: 1))
                .foregroundStyle(.clear)
                .lineLimit(1)
                .allowsHitTesting(false)
                .accessibilityIdentifier(Self.id)
        }
    }
}
#endif
