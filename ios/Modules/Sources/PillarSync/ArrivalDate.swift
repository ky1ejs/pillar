import Foundation

extension GmailMessage {
    /// Gmail's `internalDate` can be the sender's `Date`, hours before the message reached the mailbox.
    private static let longestDelay: TimeInterval = 7 * 24 * 60 * 60

    /// When the message reached the mailbox, in milliseconds since 1970: the time on the topmost `Received` header,
    /// which the last server to take it added, when that is after `internalDate` by no more than `longestDelay`,
    /// and `internalDate` otherwise (decision 0186). Nil when Gmail gave no `internalDate`.
    var arrivalMilliseconds: Int64? {
        guard let internalDate = Int64(internalDate ?? "") else { return nil }
        let received = payload?.headers?.first { $0.name.caseInsensitiveCompare("Received") == .orderedSame }
        guard let date = received.flatMap({ Self.receivedDate($0.value) }) else { return internalDate }
        let arrival = Int64(date.timeIntervalSince1970) * 1000
        let delay = arrival - internalDate
        return delay > 0 && delay <= Int64(Self.longestDelay * 1000) ? arrival : internalDate
    }

    /// The date after the last `;` of a `Received` header (RFC 5322 section 3.6.7), or nil if it can't be read.
    private static func receivedDate(_ value: String) -> Date? {
        guard let semicolon = value.lastIndex(of: ";") else { return nil }
        var text = value[value.index(after: semicolon)...]
            .replacingOccurrences(of: #"\([^()]*\)"#, with: " ", options: .regularExpression)
        // The day of the week is optional and adds nothing.
        if let comma = text.firstIndex(of: ",") { text = String(text[text.index(after: comma)...]) }
        text = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "d MMM yyyy HH:mm:ss Z"
        return formatter.date(from: text)
    }
}
