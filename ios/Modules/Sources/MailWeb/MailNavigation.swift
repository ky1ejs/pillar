import Foundation
import WebKit

/// What a navigation in a mail's web view does.
public enum MailNavigation: Equatable, Sendable {
    /// The mail's own document, as the web view first loads it.
    case load
    /// A tapped web link: it opens in the system browser, never in the mail.
    case openInBrowser(URL)
    /// Anything else: other links (`mailto:` until compose exists, `javascript:`), frames, forms, refreshes.
    case ignore

    /// The rule: only the first load of the mail's own document goes ahead in the web view.
    public static func decide(_ url: URL?, type: WKNavigationType, isMainFrame: Bool) -> MailNavigation {
        guard let url else { return .ignore }
        let scheme = url.scheme?.lowercased()
        if type == .linkActivated {
            return scheme == "http" || scheme == "https" ? .openInBrowser(url) : .ignore
        }
        // `loadHTMLString(_:baseURL: nil)` loads the mail as `about:blank`.
        if type == .other, isMainFrame, url.absoluteString == "about:blank" { return .load }
        return .ignore
    }
}
