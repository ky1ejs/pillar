#if DEBUG
import Bugger
import PillarAvatars
import PillarRoot
import PillarSync
import SwiftUI

/// What only the iPhone app's UI tests ask of it, beside the scenarios (`UITestScenarios`, which has the rest).
extension UITestScenarios {
    static let reportName = "dev.kylejs.pillar.ui-tests.report"
    static let reportRequested = Notification.Name(reportName)
    static let pasteName = "dev.kylejs.pillar.ui-tests.paste"

    /// `reportName` opens a bug report. `pasteName` pastes the pasteboard into the recipient field that has the cursor
    /// (`RecipientKeyHandler.pasteForUITests()`).
    static let iPhoneCommands: [String: @MainActor () async -> Void] = [
        reportName: { NotificationCenter.default.post(name: reportRequested, object: nil) },
        pasteName: { await RecipientKeyHandler.pasteForUITests() },
    ]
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
