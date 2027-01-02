import Foundation
import PillarStore
import Testing
@testable import PillarSync

struct ArrivalDateTests {
    /// 30 Dec 2026 10:41:40 UTC.
    private let sent: Int64 = 1_798_627_300_000

    private func date(received: [String], internalDate: Int64) throws -> Int64 {
        let headers = received.map { ["name": "Received", "value": $0] }
        let json: [String: Any] = [
            "id": "m1", "threadId": "t1", "internalDate": String(internalDate), "payload": ["headers": headers],
        ]
        let data = try JSONSerialization.data(withJSONObject: json)
        let message = try JSONDecoder().decode(GmailMessage.self, from: data).storeMessage
        return Int64((message.internalDate.timeIntervalSince1970 * 1000).rounded())
    }

    @Test func aDelayedMessageTakesTheTopmostReceivedTime() throws {
        let received = [
            "by 2002:db8::1 with SMTP id a1csp1;\r\n        Wed, 30 Dec 2026 17:29:28 -0800 (PST)",
            "from mail.example.com by mx.example.com; Wed, 30 Dec 2026 10:41:41 +0000",
        ]
        #expect(try date(received: received, internalDate: sent) == 1_798_680_568_000)
        #expect(try date(received: ["by mx.example.com; 30 Dec 2026 12:41:40 +0100"], internalDate: sent)
            == sent + 3_600_000)
    }

    @Test(arguments: [
        [],
        ["by mx.example.com with no date"],
        ["by mx.example.com; not a date"],
        // Earlier than Gmail's date.
        ["by mx.example.com; Wed, 30 Dec 2026 10:00:00 +0000"],
        // Added long after, as by an import.
        ["by import.example.com; Fri, 8 Jan 2027 10:41:40 +0000"],
    ])
    func otherwiseGmailsDateStands(received: [String]) throws {
        #expect(try date(received: received, internalDate: sent) == sent)
    }
}
