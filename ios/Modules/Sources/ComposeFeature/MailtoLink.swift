import PillarSync
import SwiftUI

extension EnvironmentValues {
    /// Changes each time a `mailto:` link arrives (`ComposeOpener.mailtoArrivals`): a view with a sheet of its own up
    /// closes it, as compose can't show over it.
    @Entry public var mailtoArrivals = 0
}

/// A `mailto:` link iOS handed the app, read as RFC 6068 has it: recipients in its path and `to`, then `cc`, `bcc`,
/// `subject` and `body`. Any website or app can write one, so it only fills in a mail Kyle sees before it is sent, and
/// every other field is dropped: `from` (the picker decides, FR-21), `attach`, and threading headers.
public struct MailtoLink: Equatable, Sendable {
    var to = ""
    var cc = ""
    var bcc = ""
    var subject = ""
    var body = ""

    /// Nil when `url` isn't a `mailto:` link.
    public init?(_ url: URL) {
        guard url.scheme?.lowercased() == "mailto",
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        var fields: [String: [String]] = [:]
        // Split before decoding, so an encoded `&` or `=` stays in its value. A `+` is a plus here, not a space.
        for field in (parts.percentEncodedQuery ?? "").split(separator: "&") {
            let pair = field.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2 else { continue }
            fields[Self.decode(pair[0]).lowercased(), default: []].append(Self.decode(pair[1]))
        }
        let recipients = { (values: [String]) in values.filter { !$0.isEmpty }.joined(separator: ", ") }
        to = recipients([Self.decode(parts.percentEncodedPath)] + (fields["to"] ?? []))
        cc = recipients(fields["cc"] ?? [])
        bcc = recipients(fields["bcc"] ?? [])
        // One line: a line break can't be sent in a header (`MIMEBuildError.controlCharacterInHeader`).
        // Not `CharacterSet.controlCharacters`, which also holds the joiners in emoji and Persian text.
        subject = (fields["subject"]?.first ?? "").unicodeScalars
            .split { $0.properties.generalCategory == .control || CharacterSet.newlines.contains($0) }
            .map { String($0) }.joined(separator: " ")
        body = (fields["body"] ?? []).joined(separator: "\n")
            .replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    }

    /// The new mail it asks for.
    var draft: Draft {
        Draft(id: UUID(), to: to, cc: cc, bcc: bcc, subject: subject, body: body)
    }

    private static func decode(_ text: some StringProtocol) -> String {
        text.removingPercentEncoding ?? String(text)
    }
}
