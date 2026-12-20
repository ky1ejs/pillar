import Foundation
import PillarStore
import Testing
@testable import Pillar

/// The rules a Reply, Reply All and Forward open with (`ReplyRules`), one test or more each. Made-up people on
/// example.com; the account's addresses are `ComposeFixture`'s primary and alias.
struct ReplyRulesTests {
    private let addresses = [ComposeFixture.primary, ComposeFixture.alias]
    private let ada = EmailAddress(name: "Ada Fernsby", address: "ada@example.com")
    private let bruno = EmailAddress(name: "Bruno Quill", address: "bruno@example.com")
    private let cleo = EmailAddress(address: "cleo@example.com")
    private let sam = EmailAddress(name: "Sam Tester", address: "sam@example.com")
    private let alias = EmailAddress(name: "Sam at Work", address: "sam.alias@example.com")
    private let utc = TimeZone(identifier: "UTC")!
    private let locale = Locale(identifier: "en_US")
    private let date = Date(timeIntervalSince1970: 1_797_000_000) // 2026-12-12

    private func message(
        from: EmailAddress? = nil, to: [EmailAddress]? = nil, cc: [EmailAddress] = [], replyTo: [EmailAddress] = [],
        subject: String = "Spring fair", messageID: String? = "<m1@mail.example.com>", references: String? = nil
    ) -> Message {
        Message(
            id: "m1", threadID: "t1", internalDate: date, labelIDs: ["INBOX"], snippet: "",
            headers: MessageHeaders(
                subject: subject, from: from ?? ada, to: to ?? [sam], cc: cc, replyTo: replyTo,
                rfc822MessageID: messageID, references: references))
    }

    private func plain(_ text: String) -> [MessagePart] {
        [MessagePart(partID: "0", mimeType: "text/plain", text: text, size: text.utf8.count)]
    }

    private func draft(
        _ kind: Draft.Kind, _ original: Message, parts: [MessagePart] = [], addresses: [SendAsAddress]? = nil
    ) -> Draft {
        ReplyRules.draft(
            kind, to: original, parts: parts, addresses: addresses ?? self.addresses, locale: locale, timeZone: utc)
    }

    // MARK: From (FR-22)

    /// FR-22: a mail sent to the alias gives a reply from the alias, though the primary address is the default.
    @Test func fr22AReplyToMailSentToTheAliasIsFromTheAlias() {
        let original = message(to: [alias])
        #expect(draft(.reply, original).from == "sam.alias@example.com")
        #expect(draft(.replyAll, original).from == "sam.alias@example.com")
        #expect(draft(.forward, original).from == "sam.alias@example.com")
    }

    /// FR-22: the first of the account's addresses in To wins, then Cc.
    @Test func fr22TheFirstAddressInToThenCcIsTheFrom() {
        #expect(ReplyRules.from(message(to: [bruno, alias, sam]), addresses: addresses) == "sam.alias@example.com")
        #expect(ReplyRules.from(message(to: [bruno], cc: [alias]), addresses: addresses) == "sam.alias@example.com")
        #expect(ReplyRules.from(message(to: [sam], cc: [alias]), addresses: addresses) == "sam@example.com")
    }

    /// FR-22: matching ignores case.
    @Test func fr22MatchingTheAddressIgnoresCase() {
        let shouted = EmailAddress(address: "Sam.Alias@Example.COM")
        #expect(ReplyRules.from(message(to: [shouted]), addresses: addresses) == "sam.alias@example.com")
    }

    /// FR-22: with none of the account's addresses in To or Cc, as for a list mail or a Bcc, the default.
    @Test func fr22WithNoneOfTheAddressesTheDefaultIsTheFrom() {
        let list = EmailAddress(address: "garden@example.com")
        #expect(ReplyRules.from(message(to: [list]), addresses: addresses) == "sam@example.com")
        var defaultAlias = ComposeFixture.alias
        defaultAlias.isDefault = true
        var primary = ComposeFixture.primary
        primary.isDefault = false
        #expect(ReplyRules.from(message(to: [list]), addresses: [primary, defaultAlias]) == "sam.alias@example.com")
        #expect(ReplyRules.from(message(to: [list]), addresses: []) == nil)
    }

    /// A reply to a mail the account sent goes from the address it was sent from.
    @Test func aReplyToOwnMailIsFromTheAddressItWasSentFrom() {
        #expect(ReplyRules.from(message(from: alias, to: [ada]), addresses: addresses) == "sam.alias@example.com")
    }

    // MARK: To and Cc

    @Test func aReplyGoesToTheSender() {
        let reply = draft(.reply, message(to: [sam, bruno], cc: [cleo]))
        #expect(reply.to == "ada@example.com")
        #expect(reply.cc.isEmpty)
    }

    @Test func aReplyGoesToReplyToWhenThereIsOne() {
        let list = EmailAddress(name: "Garden Club", address: "garden@example.com")
        #expect(draft(.reply, message(replyTo: [list])).to == "garden@example.com")
    }

    @Test func aReplyToOwnMailGoesToThatMailsTo() {
        let reply = draft(.reply, message(from: sam, to: [ada, bruno], cc: [cleo]))
        #expect(reply.to == "ada@example.com, bruno@example.com")
        #expect(reply.cc.isEmpty)
    }

    /// Reply All: the other To and Cc addresses as Cc, none of the account's own, none twice, none already in To.
    @Test func replyAllCopiesEveryoneElseOnceAndNoneOfTheAccountsAddresses() {
        let shoutedBruno = EmailAddress(address: "BRUNO@example.com")
        let original = message(to: [sam, bruno, ada], cc: [alias, cleo, shoutedBruno])
        let reply = draft(.replyAll, original)
        #expect(reply.to == "ada@example.com")
        #expect(reply.cc == "bruno@example.com, cleo@example.com")
    }

    @Test func replyAllToOwnMailCopiesItsCc() {
        let reply = draft(.replyAll, message(from: sam, to: [ada], cc: [bruno, alias, ada]))
        #expect(reply.to == "ada@example.com")
        #expect(reply.cc == "bruno@example.com")
    }

    @Test func aForwardHasNoRecipients() {
        let forward = draft(.forward, message(to: [sam], cc: [bruno]))
        #expect(forward.to.isEmpty && forward.cc.isEmpty && forward.bcc.isEmpty)
    }

    // MARK: Subject

    @Test func reIsAddedOnceAndNeverStacked() {
        #expect(draft(.reply, message(subject: "Spring fair")).subject == "Re: Spring fair")
        #expect(draft(.reply, message(subject: "Re: Spring fair")).subject == "Re: Spring fair")
        #expect(draft(.replyAll, message(subject: "RE: Spring fair")).subject == "RE: Spring fair")
        #expect(draft(.reply, message(subject: "re:Spring fair")).subject == "re:Spring fair")
        #expect(draft(.reply, message(subject: "")).subject == "Re: ")
    }

    @Test func fwdIsAddedOnceAndNeverStacked() {
        #expect(draft(.forward, message(subject: "Spring fair")).subject == "Fwd: Spring fair")
        #expect(draft(.forward, message(subject: "FWD: Spring fair")).subject == "FWD: Spring fair")
        #expect(draft(.forward, message(subject: "Fw: Spring fair")).subject == "Fw: Spring fair")
        #expect(draft(.forward, message(subject: "Re: Spring fair")).subject == "Fwd: Re: Spring fair")
    }

    // MARK: Threading

    @Test func aReplyCarriesTheThreadingHeadersAndTheThread() {
        let original = message(references: "<m0@mail.example.com>\r\n <m00@mail.example.com>")
        let expected = Draft.Threading(
            threadID: "t1", inReplyTo: "<m1@mail.example.com>",
            references: ["<m0@mail.example.com>", "<m00@mail.example.com>", "<m1@mail.example.com>"])
        #expect(draft(.reply, original).threading == expected)
        #expect(draft(.replyAll, original).threading == expected)
    }

    @Test func aReplyToAMailWithNoReferencesReferencesItAlone() {
        #expect(draft(.reply, message()).threading?.references == ["<m1@mail.example.com>"])
    }

    /// A malformed or missing id is left out rather than sent, so the send can't fail on it; the thread stays.
    @Test func malformedIDsAreLeftOut() {
        let original = message(messageID: "no brackets", references: "junk <m0@mail.example.com> <bad id>")
        #expect(draft(.reply, original).threading
            == Draft.Threading(threadID: "t1", inReplyTo: nil, references: ["<m0@mail.example.com>"]))
        #expect(draft(.reply, message(messageID: nil)).threading
            == Draft.Threading(threadID: "t1", inReplyTo: nil, references: []))
    }

    @Test func aForwardCarriesNoThreading() {
        #expect(draft(.forward, message(references: "<m0@mail.example.com>")).threading == nil)
    }

    // MARK: Body

    /// The body starts empty, above the attribution and the original's text, each line quoted.
    @Test func aReplyQuotesTheOriginalBelowAnEmptyStart() {
        let reply = draft(.reply, message(), parts: plain("Are we on?\r\n\r\nAda"))
        let when = date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: locale, timeZone: utc))
        #expect(reply.body == "\n\nOn \(when), Ada Fernsby <ada@example.com> wrote:\n> Are we on?\n> \n> Ada")
        #expect(reply.body.hasPrefix("\n\nOn Dec 12, 2026"))
    }

    @Test func aSenderWithNoNameIsQuotedByAddress() {
        let reply = draft(.reply, message(from: cleo), parts: plain("Hi"))
        #expect(reply.body.contains(", cleo@example.com wrote:\n> Hi"))
    }

    /// An HTML-only original is quoted as its text; with a plain part too, the plain part is quoted.
    @Test func anHTMLOnlyOriginalIsQuotedAsText() {
        let html = "<div><p>Count me in.</p><p>I&#39;ll book <b>three</b>.</p></div>"
        let parts = [MessagePart(partID: "1", mimeType: "text/html", text: html, size: html.utf8.count)]
        #expect(draft(.reply, message(), parts: parts).body.hasSuffix("wrote:\n> Count me in.\n> I'll book three."))
        #expect(draft(.reply, message(), parts: parts + plain("Plain words.")).body.hasSuffix("wrote:\n> Plain words."))
    }

    @Test func anAttachedTextFileIsNotQuoted() {
        let notes = MessagePart(partID: "2", mimeType: "text/plain", filename: "notes.txt", text: "Notes.", size: 6)
        #expect(draft(.reply, message(), parts: plain("Body.") + [notes]).body.hasSuffix("wrote:\n> Body."))
    }

    /// A forward holds the original's From, Date, Subject and To above its text, unquoted.
    @Test func aForwardHoldsTheOriginalUnderItsHeaders() {
        let forward = draft(.forward, message(to: [sam, bruno], cc: [cleo]), parts: plain("Are we on?\nAda"))
        let when = date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: locale, timeZone: utc))
        #expect(forward.body == """


            ---------- Forwarded message ----------
            From: Ada Fernsby <ada@example.com>
            Date: \(when)
            Subject: Spring fair
            To: Sam Tester <sam@example.com>, Bruno Quill <bruno@example.com>
            Cc: cleo@example.com

            Are we on?
            Ada
            """)
        #expect(!forward.body.contains("> "))
    }

    @Test func theDraftRemembersWhatItIs() {
        #expect(draft(.reply, message()).kind == .reply)
        #expect(draft(.replyAll, message()).kind == .replyAll)
        #expect(draft(.forward, message()).kind == .forward)
    }
}
