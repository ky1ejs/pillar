import Foundation
import Testing
@testable import MailWeb

// The mail web view's rules that need no web view: where a link goes, what goes in front of a mail and what may load, and
// the sums behind its height and zoom. ios/PillarTests/Mail/MailWebViewTests.swift has the page itself, on the iPhone.
struct MailNavigationTests {
    private let mail = URL(string: "about:blank")!

    @Test func onlyTheMailsOwnDocumentLoads() {
        #expect(MailNavigation.decide(mail, type: .other, isMainFrame: true) == .load)
        // A frame, a refresh to the web, a form, a reload: none goes ahead.
        #expect(MailNavigation.decide(URL(string: "about:srcdoc")!, type: .other, isMainFrame: false) == .ignore)
        #expect(MailNavigation.decide(mail, type: .other, isMainFrame: false) == .ignore)
        let web = URL(string: "https://www.example.com/")!
        #expect(MailNavigation.decide(web, type: .other, isMainFrame: true) == .ignore)
        #expect(MailNavigation.decide(web, type: .formSubmitted, isMainFrame: true) == .ignore)
        #expect(MailNavigation.decide(mail, type: .reload, isMainFrame: true) == .ignore)
        #expect(MailNavigation.decide(nil, type: .other, isMainFrame: true) == .ignore)
    }

    @Test func aTappedWebLinkOpensInTheBrowser() {
        let https = URL(string: "https://www.example.com/fair")!
        let http = URL(string: "HTTP://www.example.com/")!
        #expect(MailNavigation.decide(https, type: .linkActivated, isMainFrame: true) == .openInBrowser(https))
        #expect(MailNavigation.decide(http, type: .linkActivated, isMainFrame: true) == .openInBrowser(http))
    }

    /// FR-26 for links, and compose doesn't exist yet: `javascript:`, `mailto:` and other links do nothing.
    @Test func otherTappedLinksDoNothing() {
        for link in ["javascript:document.title='x'", "mailto:ada@example.com", "tel:5550100", "about:blank",
                     "data:text/html,hi", "file:///etc/hosts"] {
            #expect(MailNavigation.decide(URL(string: link)!, type: .linkActivated, isMainFrame: true) == .ignore,
                    "\(link)")
        }
    }
}

struct MailHTMLTests {
    @Test func thePolicyComesBeforeTheMail() throws {
        let document = MailHTML.document("<p>Hi</p>")
        let policy = try #require(document.range(of: "Content-Security-Policy"))
        let mail = try #require(document.range(of: "<p>Hi</p>"))
        #expect(policy.lowerBound < mail.lowerBound)
        #expect(document.hasSuffix("<p>Hi</p>"))
    }

    @Test func aDoctypeStaysFirst() {
        let document = MailHTML.document("\n  <!DOCTYPE html><html><body>Hi</body></html>")
        #expect(document.hasPrefix("<!DOCTYPE html><meta http-equiv=\"Content-Security-Policy\""))
        #expect(document.hasSuffix("<html><body>Hi</body></html>"))
    }

    /// FR-27: a doctype behind what HTML's parser lets stand before one (a byte order mark, whitespace, comments,
    /// `<?xml?>`) still comes before the app's head, so the mail stays in standards mode (decision 0068).
    @Test func aDoctypeBehindCommentsStaysAheadOfTheHead() {
        let mail = "<html><body>Hi</body></html>"
        let cases = [
            ("\u{FEFF}<!DOCTYPE html>", "<!DOCTYPE html>"),
            ("<!-- template 3 -->\n<!doctype html>", "<!-- template 3 -->\n<!doctype html>"),
            (" \r\n<!-- a -- b --->\t<!---->\n<!DOCTYPE html>", "<!-- a -- b --->\t<!---->\n<!DOCTYPE html>"),
            (#"<?xml version="1.0"?><!DOCTYPE html PUBLIC "-//W3C//DTD XHTML 1.0 Strict//EN">"#,
             #"<?xml version="1.0"?><!DOCTYPE html PUBLIC "-//W3C//DTD XHTML 1.0 Strict//EN">"#),
        ]
        for (prolog, kept) in cases {
            let document = MailHTML.document(prolog + mail)
            #expect(document.hasPrefix(kept + #"<meta http-equiv="Content-Security-Policy""#), "\(document)")
            #expect(document.hasSuffix(mail))
        }
    }

    /// FR-25: the head goes ahead of the mail's markup wherever the parser would read markup before the doctype:
    /// after a comment that ends early (`<!-->`, `<!--->`, `--!>`), text, a tag, or a comment with no end.
    @Test func markupBeforeADoctypeNeverComesAheadOfThePolicy() {
        for mail in ["<!--><img src=x><!-- --><!DOCTYPE html>", "<!---><p>Hi</p>--><!DOCTYPE html>",
                     "<!-- a --!><p>Hi</p>--><!DOCTYPE html>", "Hi<!DOCTYPE html>", "<p>Hi</p><!DOCTYPE html>",
                     "\u{A0}<!DOCTYPE html>", "<!-- open <!DOCTYPE html", "<!-- a > b --><!DOCTYPE html>"] {
            let document = MailHTML.document(mail)
            #expect(document.hasPrefix(#"<meta http-equiv="Content-Security-Policy""#), "\(mail)")
            #expect(document.hasSuffix(mail), "\(mail)")
        }
    }

    /// FR-25, FR-26: the one policy every mail gets. No script, frame, form or base URL, and nothing remote:
    /// images only from the mail's own parts and the app's scheme (decision 0069).
    @Test func thePolicyAllowsNoScriptAndNoRemoteImages() {
        #expect(MailHTML.contentSecurityPolicy == "default-src 'none'; style-src 'unsafe-inline'; "
            + "img-src data: cid: pillar-image:; font-src data:; media-src data:; form-action 'none'; base-uri 'none'")
    }

    /// FR-25: image requests send no referrer.
    @Test func theHeadSendsNoReferrer() throws {
        let document = MailHTML.document("<p>Hi</p>")
        let referrer = try #require(document.range(of: #"<meta name="referrer" content="no-referrer">"#))
        let mail = try #require(document.range(of: "<p>Hi</p>"))
        #expect(referrer.lowerBound < mail.lowerBound)
    }

    /// FR-25: the mail's markup goes to the web view as it is, images and all; WebKit's DOM is what the check reads.
    @Test func theMarkupIsLoadedAsItIs() {
        let mail = #"<img src="https://a.example.com/p.gif" width="1" height="1"><img src="https://a.example.com/r.png">"#
        #expect(MailHTML.document(mail).hasSuffix(mail))
    }

    /// FR-25: the rule list blocks every URL with an authority, images too, with no exception (decision 0069).
    @Test func theRulesBlockEveryURLWithAnAuthority() throws {
        let rules = try #require(try JSONSerialization.jsonObject(with: Data(MailHTML.rules.utf8)) as? [[String: Any]])
        #expect(rules.count == 1)
        #expect((rules[0]["trigger"] as? [String: Any])?["url-filter"] as? String == "^[a-z0-9+.-]+://")
        #expect((rules[0]["trigger"] as? [String: Any])?["resource-type"] == nil)
        #expect((rules[0]["action"] as? [String: Any])?["type"] as? String == "block")
    }
}

struct MailHeightTests {
    @Test func theHeightIsWholePointsAndCapped() {
        #expect(MailHeight.height(measured: 120.2) == 121)
        #expect(MailHeight.height(measured: 0) == 1)
        #expect(MailHeight.height(measured: -5) == 1)
        #expect(MailHeight.height(measured: .infinity) == 1)
        #expect(MailHeight.height(measured: 1_000_000) == MailHeight.maximum)
    }

    /// Setting the height changes the content size at the same width, which must not measure again: that is the
    /// loop a `100vh` mail grew without end in.
    @Test func onlyANewWidthMeasuresAgain() {
        #expect(!MailHeight.measuresAgain(measuredAt: nil, width: 390))
        #expect(!MailHeight.measuresAgain(measuredAt: 390, width: 390))
        #expect(!MailHeight.measuresAgain(measuredAt: 390, width: 390.2))
        #expect(MailHeight.measuresAgain(measuredAt: 200, width: 700))
        #expect(MailHeight.measuresAgain(measuredAt: 700, width: 200))
    }
}

/// FR-27 (odd mail 16): a mail wider than its view is zoomed out to fit it, never past `minimumZoom`.
struct MailWidthTests {
    @Test func aWideMailIsZoomedOutToFit() {
        #expect(abs(MailWidth.zoom(content: 900, viewport: 390, at: 1) - 390.0 / 900.0) < 1e-9)
        // Measured again after a zoom: the viewport is wider in CSS pixels, and the zoom is a share of the old one.
        #expect(abs(MailWidth.zoom(content: 1000, viewport: 900, at: 0.5) - 0.45) < 1e-9)
        #expect(MailWidth.zoom(content: 10_000, viewport: 390, at: 1) == MailWidth.minimumZoom)
    }

    @Test func aMailThatFitsKeepsItsZoom() {
        #expect(MailWidth.zoom(content: 390, viewport: 390, at: 1) == 1)
        #expect(MailWidth.zoom(content: 390.4, viewport: 390, at: 1) == 1)
        #expect(MailWidth.zoom(content: 200, viewport: 390, at: 0.5) == 0.5)
        #expect(MailWidth.zoom(content: .infinity, viewport: 390, at: 1) == 1)
        #expect(MailWidth.zoom(content: 900, viewport: 0, at: 1) == 1)
    }

    /// A viewport read mid-resize, still at the old width, is told apart from one that matches the view.
    @Test func aViewportFromBeforeAResizeDoesntMatch() {
        #expect(MailWidth.viewportMatches(390, at: 1, width: 390))
        #expect(MailWidth.viewportMatches(900, at: 390.0 / 900.0, width: 390))
        #expect(MailWidth.viewportMatches(391, at: 1, width: 390.5))
        #expect(!MailWidth.viewportMatches(200, at: 1, width: 700))
        #expect(!MailWidth.viewportMatches(.nan, at: 1, width: 700))
    }
}
