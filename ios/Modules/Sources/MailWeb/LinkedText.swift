import Foundation
import PillarSync

extension MessageText {
    /// Plain text with each web address in it as a link. Only what a tapped link in an HTML mail may open
    /// (`MailNavigation`) becomes one: http and https, so an email address or a phone number stays text.
    public static func linked(_ text: String) -> AttributedString {
        let linked = NSMutableAttributedString(string: text)
        let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
        for match in detector?.matches(in: text, range: NSRange(location: 0, length: linked.length)) ?? [] {
            guard let url = match.url,
                  case .openInBrowser = MailNavigation.decide(url, type: .linkActivated, isMainFrame: true)
            else { continue }
            linked.addAttribute(.link, value: url, range: match.range)
        }
        return AttributedString(linked)
    }
}
