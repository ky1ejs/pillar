import Foundation
import GRDB
import PillarStore

/// Made-up people and messages. Every address is on example.com.
enum Fixtures {
    static let ada = EmailAddress(name: "Ada Fernsby", address: "ada@example.com")
    static let bruno = EmailAddress(name: "Bruno Quill", address: "bruno@example.com")
    static let cleo = EmailAddress(name: "", address: "cleo@example.com")
    static let me = EmailAddress(name: "Sam Tester", address: "sam@example.com")

    static let start = Date(timeIntervalSince1970: 1_790_000_000)

    static func message(
        _ id: String,
        thread: String,
        minutes: Double,
        from: EmailAddress = ada,
        subject: String = "Lunch on Friday",
        snippet: String? = nil,
        labels: Set<String> = [Label.inboxID]
    ) -> Message {
        Message(
            id: id,
            threadID: thread,
            internalDate: start.addingTimeInterval(minutes * 60),
            labelIDs: labels,
            snippet: snippet ?? "Snippet of \(id)",
            headers: MessageHeaders(
                subject: subject,
                from: from,
                to: [me],
                cc: [],
                rfc822MessageID: "<\(id)@mail.example.com>"
            )
        )
    }
}

enum ObservationTimeout: Error {
    case noMatchingValue
}

/// Iterates an observation until it delivers a value that `matches`, and returns that value.
func nextValue<Value: Sendable>(
    _ iterator: inout AsyncValueObservation<Value>.Iterator,
    where matches: (Value) -> Bool
) async throws -> Value {
    while let value = try await iterator.next() {
        if matches(value) { return value }
    }
    throw ObservationTimeout.noMatchingValue
}
