import Foundation
import PillarStore

/// Made-up people on example.com, and a store with their mail.
enum Cached {
    static let ada = EmailAddress(name: "Ada Fernsby", address: "ada@example.com")
    static let bruno = EmailAddress(name: "Bruno Quill", address: "bruno@example.com")
    static let me = EmailAddress(name: "Sam Tester", address: "sam@example.com")

    static func message(_ id: String, thread: String, minutes: Double, from: EmailAddress, subject: String,
                        labels: Set<String> = [Label.inboxID]) -> Message {
        Message(id: id, threadID: thread, internalDate: Date(timeIntervalSince1970: 1_797_000_000 + minutes * 60),
                labelIDs: labels, snippet: "Snippet of \(id)",
                headers: MessageHeaders(subject: subject, from: from, to: [me], cc: [ada]))
    }

    /// A store holding a synced inbox: a thread with a reply, and a single-message thread, all with bodies.
    static func store() throws -> MailStore {
        let store = try MailStore.inMemory()
        let plain = { (text: String) in [MessagePart(partID: "0", mimeType: "text/plain", text: text, size: text.utf8.count)] }
        let html = [MessagePart(partID: "1", mimeType: "text/html", text: "<p>Count me <b>in</b>.</p>", size: 26)]
        try store.apply(SyncBatch(
            messages: [
                message("m1", thread: "t-lunch", minutes: 0, from: ada, subject: "Lunch on Friday"),
                message("m2", thread: "t-lunch", minutes: 30, from: bruno, subject: "Re: Lunch on Friday",
                        labels: [Label.inboxID, Label.unreadID]),
                message("m3", thread: "t-garden", minutes: 10, from: ada, subject: "Garden club minutes"),
            ],
            bodyParts: ["m1": plain("Are we still on for Friday?"), "m2": html, "m3": plain("Bulbs arrive soon.")],
            historyID: "100"))
        return store
    }
}
