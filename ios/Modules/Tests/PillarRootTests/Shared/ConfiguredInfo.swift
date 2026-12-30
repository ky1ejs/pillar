import Foundation
import PillarStore

/// A build's Info.plist with made-up sign-in settings, under the keys `AppConfig` reads.
let configuredInfo: [String: any Sendable] = [
    "PillarGoogleClientID": "1234-abcd.apps.googleusercontent.com",
    "PillarGoogleURLScheme": "com.googleusercontent.apps.1234-abcd",
    "PillarGoogleServerClientID": "5678-efgh.apps.googleusercontent.com",
    "PillarServiceBaseURL": "https://pillar.example.com",
]

extension SyncBatch {
    /// One made-up mail in the inbox, as a finished sync leaves it.
    static var oneMail: SyncBatch {
        let ada = EmailAddress(name: "Ada Fernsby", address: "ada@example.com")
        return SyncBatch(
            messages: [Message(
                id: "m1", threadID: "t1", internalDate: Date(timeIntervalSince1970: 1_797_000_000),
                labelIDs: [Label.inboxID], snippet: "Are we still on for Friday?",
                headers: MessageHeaders(subject: "Lunch on Friday", from: ada))],
            historyID: "100")
    }
}
