import Bugger
import Foundation
import Observation
import PillarStore
import SwiftUI
import Testing
import UIKit
@testable import Pillar

/// What Bugger's screenshot holds over fixture mail: the inbox rows and the thread are black while they are the
/// screen in view, and unmarked while a sheet covers them (`mailIsCovered`), so the sheet is what the shot shows.
/// Each capture is attached as a PNG, which `scripts/test-ios` exports to `ios/build/attachments`.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct MailScreenshotTests {
    @Test func theInboxRowsAreBlackUntilASheetCoversThem() async throws {
        let mail = MailModel(store: try Fixture.store(), syncer: ScriptedSyncer())
        #expect(mail.threads.count == 2)
        let cover = Cover()
        let screen = try Screen(InboxHost(mail: mail, cover: cover))
        defer { screen.close() }

        let shown = try await screen.capture(until: { $0 > 0.5 })
        Attachment.record(shown.data, named: "inbox-capture.png")
        #expect(shown.longestBlackRun > 0.5, "The inbox rows aren't black")

        cover.isCovered = true
        let covered = try await screen.capture(until: { $0 < 0.25 })
        Attachment.record(covered.data, named: "inbox-covered-capture.png")
        #expect(covered.longestBlackRun < 0.25, "The rows stay black under a sheet")

        cover.isCovered = false
        let uncovered = try await screen.capture(until: { $0 > 0.5 })
        #expect(uncovered.longestBlackRun > 0.5, "The rows aren't black again once the sheet goes")
    }

    @Test func theThreadIsBlack() async throws {
        let thread = ThreadModel(threadID: "t-lunch", store: try Fixture.store())
        #expect(thread.messages.count == 2)
        let screen = try Screen(NavigationStack { ThreadView(model: thread) })
        defer { screen.close() }

        let shown = try await screen.capture(until: { $0 > 0.5 })
        Attachment.record(shown.data, named: "thread-capture.png")
        #expect(shown.longestBlackRun > 0.5, "The thread isn't black")
        #expect(shown.blackRows > 0.3, "Less than a third of the thread's screen is black")
    }
}

@MainActor
@Observable
private final class Cover {
    var isCovered = false
}

private struct InboxHost: View {
    let mail: MailModel
    let cover: Cover

    var body: some View {
        NavigationStack { InboxView(mail: mail) }
            .environment(\.mailIsCovered, cover.isCovered)
    }
}

/// A window of its own in the test host's scene, captured the way Bugger captures a report's screenshot.
@MainActor
private final class Screen {
    let scene: UIWindowScene
    let window: UIWindow

    init(_ view: some View) throws {
        scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: view)
        window.isHidden = false
    }

    func close() {
        window.isHidden = true
        window.rootViewController = nil
    }

    /// Captures until `accept` takes the longest black run, or about 5 seconds pass; returns the last capture.
    func capture(until accept: (Double) -> Bool) async throws -> Capture {
        var last: Capture?
        for _ in 0..<50 {
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
            let window = self.window
            let attachment = BuggerScreenCapture.capture(scene: scene, includingWindow: { $0 === window })
            let capture = try Capture(data: try #require(attachment?.data))
            last = capture
            if accept(capture.longestBlackRun) { break }
        }
        return try #require(last)
    }
}

/// A capture, measured by its solid black: what Bugger paints over a marked view. Text is never this wide.
private struct Capture {
    let data: Data
    /// The longest run of black pixels along one row, as a share of the width.
    let longestBlackRun: Double
    /// The share of rows that are at least half black.
    let blackRows: Double

    init(data: Data) throws {
        self.data = data
        let image = try #require(UIImage(data: data)?.cgImage)
        let width = image.width, height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let context = try #require(CGContext(
            data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

        var longest = 0, halfBlackRows = 0
        for y in 0..<height {
            var run = 0, rowLongest = 0
            for x in 0..<width {
                let i = (y * width + x) * 4
                if pixels[i] < 8, pixels[i + 1] < 8, pixels[i + 2] < 8 {
                    run += 1
                    rowLongest = max(rowLongest, run)
                } else {
                    run = 0
                }
            }
            longest = max(longest, rowLongest)
            if rowLongest * 2 >= width { halfBlackRows += 1 }
        }
        longestBlackRun = Double(longest) / Double(width)
        blackRows = Double(halfBlackRows) / Double(height)
    }
}

/// Made-up people on example.com: a thread with a reply, and a single-message thread, all with bodies.
private enum Fixture {
    static let ada = EmailAddress(name: "Ada Fernsby", address: "ada@example.com")
    static let bruno = EmailAddress(name: "Bruno Quill", address: "bruno@example.com")
    static let me = EmailAddress(name: "Sam Tester", address: "sam@example.com")

    static func message(_ id: String, thread: String, minutes: Double, from: EmailAddress, subject: String) -> Message {
        Message(id: id, threadID: thread, internalDate: Date(timeIntervalSince1970: 1_797_000_000 + minutes * 60),
                labelIDs: [Label.inboxID], snippet: "Snippet of \(id)",
                headers: MessageHeaders(subject: subject, from: from, to: [me]))
    }

    static func store() throws -> MailStore {
        let store = try MailStore.inMemory()
        let plain = { (text: String) in [MessagePart(partID: "0", mimeType: "text/plain", text: text, size: text.utf8.count)] }
        try store.apply(SyncBatch(
            messages: [
                message("m1", thread: "t-lunch", minutes: 0, from: ada, subject: "Lunch on Friday"),
                message("m2", thread: "t-lunch", minutes: 30, from: bruno, subject: "Re: Lunch on Friday"),
                message("m3", thread: "t-garden", minutes: 10, from: ada, subject: "Garden club minutes"),
            ],
            bodyParts: ["m1": plain("Are we still on for Friday?"), "m2": plain("Count me in."),
                        "m3": plain("Bulbs arrive soon.")],
            historyID: "100"))
        return store
    }
}
