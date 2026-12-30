import Foundation
import PillarStore
import PillarSync
import Testing
@testable import ComposeFeature

/// The compose sheet's logic (`ComposeModel`) on the fake sender, and its draft (`DraftStore`). Made-up people on
/// example.com.
@MainActor
@Suite(.timeLimit(.minutes(10)))
struct ComposeModelTests {
    private func model(
        store: MailStore? = nil, sender: any MailSender = FakeMailSender(), drafts: DraftStore = .temporary(),
        draft: Draft? = nil, prefilled: Draft? = nil,
        suggest: (@Sendable (String) async -> [RecipientSuggestion])? = nil
    ) throws -> ComposeModel {
        ComposeModel(
            store: try store ?? ComposeFixture.store(), sender: sender, drafts: drafts, cache: FakeAttachmentCache(),
            draft: draft,
            prefilled: prefilled, suggest: suggest)
    }

    /// Fills in a mail that can be sent.
    private func fill(_ model: ComposeModel) {
        model.to = "ada@example.com, bruno@example.com"
        model.cc = "cleo@example.com"
        model.bcc = "dev@example.com"
        model.subject = "Lunch on Friday"
        model.body = "Are we still on?\nSam"
    }

    // MARK: From (FR-21)

    /// FR-21: the picker lists exactly the store's sendable addresses, the primary and the accepted alias but not the
    /// pending one, with the default chosen. There is no way to type another: `from` only counts when it is listed.
    @Test func fr21ThePickerListsTheSendableAddressesWithTheDefaultChosen() throws {
        let model = try model()
        #expect(model.addresses == [ComposeFixture.primary, ComposeFixture.alias])
        #expect(model.fromChoice == .menu([ComposeFixture.primary, ComposeFixture.alias]))
        #expect(model.from == "sam@example.com")
        #expect(model.fromText == "sam@example.com")
        model.from = "sam.alias@example.com"
        #expect(model.fromText == "sam.alias@example.com")
        #expect(ComposeModel.label(ComposeFixture.alias) == "Sam at Work <sam.alias@example.com>")

        fill(model)
        model.from = "sam.pending@example.com"
        #expect(!model.canSend, "An address outside the list can be sent from")
        model.from = "sam.alias@example.com"
        #expect(model.canSend)
    }

    /// FR-21: with one address it shows that address, with no menu.
    @Test func fr21OneAddressShowsWithoutAMenu() throws {
        let model = try model(store: ComposeFixture.store([ComposeFixture.primary, ComposeFixture.pending]))
        #expect(model.fromChoice == .single(ComposeFixture.primary))
        #expect(model.fromText == "sam@example.com")
        #expect(model.from == "sam@example.com")
    }

    /// A default alias is chosen over the primary address.
    @Test func theDefaultAddressIsChosenWhereverItIsListed() throws {
        var alias = ComposeFixture.alias
        alias.isDefault = true
        var primary = ComposeFixture.primary
        primary.isDefault = false
        #expect(try model(store: ComposeFixture.store([primary, alias])).from == "sam.alias@example.com")
    }

    /// Before the first send-as listing there is nothing to send from; the picker fills in once a sync stores it.
    @Test func thePickerFillsInWhenTheListingLands() async throws {
        let store = try MailStore.inMemory()
        let model = try model(store: store)
        fill(model)
        #expect(model.fromChoice == .none)
        #expect(model.fromText == "No address yet")
        #expect(!model.canSend)

        try store.replaceSendAs([ComposeFixture.primary, ComposeFixture.alias])
        try await waitForCompose("the send-as addresses") { !model.addresses.isEmpty }
        #expect(model.addresses == [ComposeFixture.primary, ComposeFixture.alias])
        #expect(model.from == "sam@example.com")
        #expect(model.canSend)
    }

    // MARK: Recipients

    @Test func eachRecipientFieldTakesSeveralAddresses() {
        #expect(ComposeModel.entries("ada@example.com, bruno@example.com;cleo@example.com\ndev@example.com ")
            == ["ada@example.com", "bruno@example.com", "cleo@example.com", "dev@example.com"])
        #expect(ComposeModel.entries(" , ").isEmpty)
    }

    @Test func anEntryThatIsNotAnAddressIsMarkedAndBlocksSend() throws {
        let model = try model()
        fill(model)
        #expect(model.canSend)

        model.cc = "cleo@example.com, cleo, bruno@example"
        #expect(model.invalidRecipients(.cc) == ["cleo", "bruno@example"])
        #expect(!model.canSend)
        model.cc = ""
        model.bcc = "Dev <dev@example.com>"
        #expect(model.invalidRecipients(.bcc) == ["Dev", "<dev@example.com>"])
        #expect(!model.canSend)
    }

    @Test func sendIsOffWithNoRecipient() throws {
        let model = try model()
        model.subject = "Lunch on Friday"
        model.body = "Are we still on?"
        #expect(!model.canSend)
        model.bcc = "ada@example.com"
        #expect(model.canSend, "A Bcc alone is a recipient")
    }

    /// PILLAR-297, criterion 1: a duplicate typed in Cc or Bcc and committed by the cursor moving to the subject is
    /// refused, and the row that shows its notice stays up while the notice does, though Cc and Bcc close. The
    /// notice's text names the address and the field it is in, and the field view announces it to VoiceOver when
    /// `notice` changes (`ComposeView`), which this model change is what lets it reach: the row now stays in the tree
    /// with the cursor gone. A unit test is enough: the view only shows `isShown(_:)` rows and posts `notice`.
    @Test(arguments: [ComposeModel.Field.cc, .bcc], [ComposeModel.Field.subject, .body])
    func aDuplicateCommittedByMovingFocusKeepsItsRowForTheNotice(
        _ field: ComposeModel.Field, _ next: ComposeModel.Field
    ) throws {
        let model = try model()
        model.setEntry(.to, "maya@example.com,")
        model.toggleCopyFields()
        model.focusMoved(to: field)
        model.setEntry(field, "Maya@Example.com")
        model.focusMoved(to: next)

        #expect(model.notice == .init(field: field, text: "Maya@Example.com is already in To"))
        #expect(!model.showsCopyFields)
        #expect(model.isShown(field), "The notice's row closed under it")
        #expect(model.list(field).entries.isEmpty)
        // The next change takes the notice and the row go.
        model.setEntry(.to, "m")
        #expect(model.notice == nil)
        #expect(!model.isShown(field))
    }

    /// PILLAR-297: the Cc/Bcc control closes Cc and Bcc while a refused duplicate's notice is up in one, whether the
    /// notice came before the tap or from the entry the tap commits as the sheet moves the cursor to To. A close always
    /// closes, every time.
    @Test(arguments: [ComposeModel.Field.cc, .bcc], ["maya@example.com,", "maya@example.com"])
    func theControlClosesARowWithANoticeUp(_ field: ComposeModel.Field, _ typed: String) throws {
        let model = try model()
        model.setEntry(.to, "maya@example.com,")
        for _ in 0..<2 {
            model.toggleCopyFields()
            model.focusMoved(to: field)
            model.setEntry(field, typed)
            model.toggleCopyFields()
            // As the sheet does (`copyFieldsControl`): the cursor goes to To unless the row stays without it.
            #expect(!model.staysWithoutCursor(field), "The notice kept the row against the control")
            model.focusMoved(to: .to)
            #expect(model.notice == .init(field: field, text: "maya@example.com is already in To"))
            #expect(!model.showsCopyFields)
            #expect(!model.isShown(field), "The closed row stayed for its notice")
            model.focusMoved(to: .subject)
            #expect(!model.isShown(field))
        }
    }

    /// PILLAR-297: a close leaves the cursor in a Cc or Bcc whose entry isn't an address. Corrected there to an address
    /// the mail already has and committed by moving to the subject, the duplicate's notice holds the row as usual.
    @Test(arguments: [ComposeModel.Field.cc, .bcc])
    func anEntryCorrectedAfterTheControlClosesKeepsItsRowForTheNotice(_ field: ComposeModel.Field) throws {
        let model = try model()
        model.setEntry(.to, "maya@example.com,")
        model.toggleCopyFields()
        model.focusMoved(to: field)
        model.setEntry(field, "bob")
        model.toggleCopyFields()
        #expect(model.staysWithoutCursor(field), "The control took the cursor out of an entry that isn't an address")
        model.setEntry(field, "")
        for character in "maya@example.com" { model.setEntry(field, model.list(field).entry + String(character)) }
        model.focusMoved(to: .subject)
        #expect(model.notice == .init(field: field, text: "maya@example.com is already in To"))
        #expect(model.isShown(field), "The notice's row closed under it")
    }

    /// PILLAR-297: the same text reported twice, with nothing changed between, as the field's binding reports one insert
    /// of several addresses, is read once: no address is refused as a repeat of itself. Typed again after a change, it
    /// is read again.
    @Test func oneInsertReportedTwiceIsReadOnce() throws {
        let model = try model()
        model.setEntry(.cc, "cleo@example.com, dev@example.com")
        model.setEntry(.cc, "cleo@example.com, dev@example.com")
        #expect(model.list(.cc).entries == ["cleo@example.com", "dev@example.com"])
        #expect(model.notice == nil)

        model.setEntry(.cc, "cleo@example.com,")
        #expect(model.notice == .init(field: .cc, text: "cleo@example.com is already in Cc"))
    }

    /// PILLAR-297, criterion 2: an invalid chip with spaces or commas, as pasted, comes back whole from the kept draft,
    /// with the chips around it as before and Send off.
    @Test func aKeptInvalidChipWithSpacesReopensWhole() throws {
        let drafts = DraftStore.temporary()
        let first = try model(drafts: drafts)
        first.subject = "Hi"
        first.setEntry(
            .to, "maya@example.com, Bob <not an address>, \"Chen, Bruno\" <not either>, ada@example.com", pasted: true)
        first.setEntry(.cc, "Cleo <nope>", pasted: true)
        let expected = ["maya@example.com", "Bob <not an address>", "\"Chen, Bruno\" <not either>", "ada@example.com"]
        #expect(first.list(.to).chips.map(\.text) == expected)
        let kept = try #require(drafts.load())

        let reopened = try model(draft: kept)
        #expect(reopened.list(.to).chips.map(\.text) == expected)
        #expect(reopened.list(.to).entry.isEmpty)
        #expect(reopened.list(.cc).chips.map(\.text) == ["Cleo <nope>"])
        #expect(reopened.to == first.to)
        #expect(!reopened.canSend)
    }

    /// PILLAR-297, criterion 2: chips made by typing, a character at a time, come back from the kept draft as they
    /// were, however their text would read as a list: none merges, splits or turns valid, and Send stays as it was.
    @Test(arguments: [
        ("<bob@example.com>", ["<bob@example.com>"]),
        ("Bob <bob@example.com>", ["Bob", "<bob@example.com>"]),
        ("\"Maya Chen\" <maya@example.com>", ["\"Maya", "Chen\"", "<maya@example.com>"]),
        ("\"Maya <x@example.com>", ["\"Maya", "<x@example.com>"]),
        ("Bob <not an address>, ada@example.com", ["Bob", "<not", "an", "address>", "ada@example.com"]),
    ])
    func typedChipsReopenAsTheyWereKept(_ typed: String, _ chips: [String]) throws {
        let drafts = DraftStore.temporary()
        let first = try model(drafts: drafts)
        first.subject = "Hi"
        first.focusMoved(to: .to)
        first.setEntry(.to, "dev@example.com,")
        for character in typed { first.setEntry(.to, first.list(.to).entry + String(character)) }
        first.focusMoved(to: .subject)
        let kept = ["dev@example.com"] + chips
        #expect(first.list(.to).chips.map(\.text) == kept)
        #expect(!first.canSend)

        let draft = try #require(drafts.load())
        #expect(draft.toChips == kept)
        let reopened = try model(draft: draft)
        #expect(reopened.list(.to).chips.map(\.text) == kept)
        #expect(reopened.list(.to).entry.isEmpty)
        #expect(!reopened.canSend, "A chip that wasn't an address reopened as one")
    }

    /// PILLAR-297: a draft with no chips kept beside its text, as one written before then, reads its text as main
    /// did: every white space and comma a separator, each entry a chip, the entry being typed too. So does a draft
    /// whose chips aren't its text split, as one a reader that didn't know the chips changed would leave.
    @Test func aDraftWithoutKeptChipsOpensAsItDid() throws {
        let json = #"""
            {"id": "6F1C2A4E-2B7A-4E39-9F2B-2D4C3E5A6B7C", "to": "maya@example.com bruno@example.com;ada@example.com",
             "cc": "Bob <not an address>, \"Bob Smith\"", "bcc": "<bob@example.com>, Bob <bob@example.com>",
             "subject": "", "body": "", "unconfirmed": false}
            """#
        let old = try JSONDecoder().decode(Draft.self, from: Data(json.utf8))
        #expect(old.toChips == nil && old.ccChips == nil && old.bccChips == nil)
        let model = try model(draft: old)
        #expect(model.list(.to).chips.map(\.text) == ["maya@example.com", "bruno@example.com", "ada@example.com"])
        #expect(model.list(.cc).chips.map(\.text) == ["Bob", "<not", "an", "address>", "\"Bob", "Smith\""])
        #expect(model.list(.bcc).chips.map(\.text) == ["<bob@example.com>", "Bob", "<bob@example.com>"])
        #expect(!model.canSend)

        var stale = Draft(id: UUID(), to: "ada@example.com, Bob <nope>", toChips: ["ada@example.com"])
        stale.subject = "Hi"
        #expect(try self.model(draft: stale).list(.to).chips.map(\.text) == ["ada@example.com", "Bob", "<nope>"])
    }

    /// PILLAR-350: an address typed as Cc's entry and never committed reopens from the kept draft as Cc's entry, not
    /// a chip, so the send's duplicate check drops it: the mail goes to maya@example.com once.
    @Test func aKeptUncommittedEntryReopensAsTheEntryAndSendChecksIt() async throws {
        let drafts = DraftStore.temporary()
        let first = try model(drafts: drafts)
        first.subject = "Hi"
        first.setEntry(.to, "maya@example.com,")
        first.setEntry(.cc, "MAYA@example.com")
        let kept = try #require(drafts.load())
        #expect(kept.ccChips == ["MAYA@example.com"] && kept.ccEntryAt == 0)
        #expect(kept.toEntryAt == nil && kept.bccEntryAt == nil)

        let sender = FakeMailSender()
        let reopened = try model(sender: sender, drafts: drafts, draft: kept)
        #expect(reopened.list(.to).chips.map(\.text) == ["maya@example.com"])
        #expect(reopened.list(.cc).entry == "MAYA@example.com")
        #expect(reopened.list(.cc).chips.isEmpty)
        #expect(reopened.cc == kept.cc)
        #expect(reopened.canSend)

        await reopened.send()

        let sent = try #require(sender.sent.first)
        #expect(sent.mail.to.map(\.address) == ["maya@example.com"])
        #expect(sent.mail.cc.isEmpty)
        #expect(reopened.notice == .init(field: .cc, text: "MAYA@example.com is already in To"))
    }

    /// A kept draft of `kind` with To's chip `to` and Cc's entry `ccEntry` uncommitted.
    private func keptDraft(_ kind: Draft.Kind, to: String, ccEntry: String) -> Draft {
        let threading = kind == .forward ? nil : Draft.Threading(
            threadID: "t1", inReplyTo: "<m1@mail.example.com>", references: ["<m1@mail.example.com>"])
        return Draft(
            id: UUID(), to: to, cc: ccEntry, subject: kind == .forward ? "Fwd: Spring fair" : "Re: Spring fair",
            body: "See you there.", kind: kind, threading: threading, toChips: [to], ccChips: [ccEntry], bccChips: [],
            ccEntryAt: 0)
    }

    /// PILLAR-350, review 6557618806: a kept reply, reply all or forward opens with its uncommitted Cc entry as it
    /// was kept, with no message, after the cursor's first placement in Body or To. Send then drops the duplicate.
    @Test(arguments: [Draft.Kind.reply, .replyAll, .forward])
    func aKeptReplyOrForwardKeepsItsEntryWhenTheCursorIsPlaced(_ kind: Draft.Kind) async throws {
        let sender = FakeMailSender()
        let model = try model(sender: sender, draft: keptDraft(kind, to: "maya@example.com", ccEntry: "MAYA@example.com"))
        let opening = try #require(model.openingField)
        #expect(opening != .cc)
        model.focusMoved(to: opening)
        #expect(model.list(.cc).entry == "MAYA@example.com", "The \(kind)'s kept entry was committed on open")
        #expect(model.list(.cc).chips.isEmpty)
        #expect(model.list(.to).chips.map(\.text) == ["maya@example.com"])
        #expect(model.notice == nil, "The \(kind) opened with a message")

        await model.send()

        let sent = try #require(sender.sent.first)
        #expect(sent.mail.to.map(\.address) == ["maya@example.com"])
        #expect(sent.mail.cc.isEmpty)
    }

    /// PILLAR-350, review 6557618806: a kept reply's invalid Cc entry stays the entry after the cursor goes to the
    /// body, and Send stays off.
    @Test func aKeptReplysInvalidEntryStaysTheEntryWhenTheCursorIsPlaced() throws {
        let model = try model(draft: keptDraft(.reply, to: "ada@example.com", ccEntry: "bob@"))
        model.focusMoved(to: model.openingField)
        #expect(model.list(.cc).entry == "bob@")
        #expect(model.list(.cc).chips.isEmpty)
        #expect(model.notice == nil)
        #expect(!model.canSend)
    }

    /// The cursor leaving a field commits that field's entry, a kept one too, with the duplicate check.
    @Test func leavingAKeptEntrysFieldCommitsIt() throws {
        let model = try model(draft: keptDraft(.reply, to: "maya@example.com", ccEntry: "MAYA@example.com"))
        model.focusMoved(to: .body)
        model.focusMoved(to: .cc)
        model.focusMoved(to: .body)
        #expect(model.list(.cc).entry.isEmpty && model.list(.cc).chips.isEmpty)
        #expect(model.notice == .init(field: .cc, text: "MAYA@example.com is already in To"))
    }

    /// PILLAR-350: an entry being typed at a chip's place, as when the chip is edited, reopens at that place.
    @Test func aKeptEntryAmongChipsReopensAtItsPlace() throws {
        let draft = Draft(
            id: UUID(), to: "ada@example.com, bru, cleo@example.com", subject: "Hi",
            toChips: ["ada@example.com", "bru", "cleo@example.com"], toEntryAt: 1)
        let list = try model(draft: draft).list(.to)
        #expect(list.chips.map(\.text) == ["ada@example.com", "cleo@example.com"])
        #expect(list.entry == "bru" && list.entryIndex == 1)
    }

    /// PILLAR-350: a draft with chips kept but no entry's place, as one written before then, opens as main did:
    /// every entry a chip, duplicates and all (decision 0123).
    @Test func aDraftWithoutAnEntryPlaceOpensEveryEntryAsAChip() throws {
        let json = #"""
            {"id": "6F1C2A4E-2B7A-4E39-9F2B-2D4C3E5A6B7C", "to": "maya@example.com", "cc": "MAYA@example.com",
             "bcc": "", "toChips": ["maya@example.com"], "ccChips": ["MAYA@example.com"], "bccChips": [],
             "subject": "Hi", "body": "", "unconfirmed": false}
            """#
        let old = try JSONDecoder().decode(Draft.self, from: Data(json.utf8))
        #expect(old.toEntryAt == nil && old.ccEntryAt == nil && old.bccEntryAt == nil)
        let model = try model(draft: old)
        #expect(model.list(.to).chips.map(\.text) == ["maya@example.com"])
        #expect(model.list(.cc).chips.map(\.text) == ["MAYA@example.com"])
        #expect(model.list(.cc).entry.isEmpty)
        #expect(model.notice == nil)
    }

    /// PILLAR-350: an entry that isn't an address, kept uncommitted, reopens as that entry, and Send stays off.
    @Test func aKeptInvalidEntryReopensAsTheEntryWithSendOff() throws {
        let drafts = DraftStore.temporary()
        let first = try model(drafts: drafts)
        first.subject = "Hi"
        first.setEntry(.to, "ada@example.com,")
        first.setEntry(.to, "bob@")
        #expect(!first.canSend)
        let kept = try #require(drafts.load())
        #expect(kept.toEntryAt == 1)

        let reopened = try model(draft: kept)
        #expect(reopened.list(.to).chips.map(\.text) == ["ada@example.com"])
        #expect(reopened.list(.to).entry == "bob@")
        #expect(reopened.invalidRecipients(.to) == ["bob@"])
        #expect(!reopened.canSend)
    }

    /// An address typed as Cc's entry and never committed is checked for duplicates when Send is tapped: the mail
    /// goes without it, and the message says where it is. The kept draft is not covered here.
    @Test func sendCommitsAnUncommittedEntryBeforeTheDuplicateCheck() async throws {
        let sender = FakeMailSender()
        let model = try model(sender: sender)
        model.subject = "Hi"
        model.setEntry(.to, "maya@example.com,")
        model.setEntry(.cc, "MAYA@example.com")
        #expect(model.canSend)

        await model.send()

        let sent = try #require(sender.sent.first)
        #expect(sent.mail.to.map(\.address) == ["maya@example.com"])
        #expect(sent.mail.cc.isEmpty)
        #expect(model.notice == .init(field: .cc, text: "MAYA@example.com is already in To"))
    }

    // MARK: Send (FR-24)

    /// FR-24: Send hands the send service one mail from the picked address, with each field as typed, and closes
    /// the sheet (`.sent`) once it has gone. The draft goes with it.
    @Test func fr24SendHandsTheServiceTheMailAsWritten() async throws {
        let sender = FakeMailSender()
        let drafts = DraftStore.temporary()
        let model = try model(sender: sender, drafts: drafts)
        fill(model)
        model.from = "sam.alias@example.com"
        #expect(drafts.load() != nil)

        await model.send()

        #expect(model.status == .sent)
        let sent = try #require(sender.sent.first)
        #expect(sender.sent.count == 1)
        #expect(sent.threadID == nil)
        #expect(sent.mail.draftID == model.id)
        #expect(sent.mail.from == EmailAddress(name: "Sam at Work", address: "sam.alias@example.com"))
        #expect(sent.mail.to.map(\.address) == ["ada@example.com", "bruno@example.com"])
        #expect(sent.mail.cc.map(\.address) == ["cleo@example.com"])
        #expect(sent.mail.bcc.map(\.address) == ["dev@example.com"])
        #expect(sent.mail.subject == "Lunch on Friday")
        #expect(sent.mail.body == "Are we still on?\nSam")
        #expect(drafts.load() == nil, "The sent mail's draft is still kept")
    }

    /// While a send is out the sheet shows progress, and a second tap sends nothing.
    @Test func aSendUnderWayCannotSendTwice() async throws {
        let sender = HeldSender()
        let model = try model(sender: sender)
        fill(model)
        let collapsed = model.toIsCollapsed

        let first = Task { await model.send() }
        try await waitForCompose("the send to go out") { sender.calls > 0 }
        #expect(model.status == .sending)
        #expect(model.isSending && !model.canSend && !model.isEditable)
        #expect(!model.canStepAside, "A link would close the sheet mid-send")
        #expect(model.toIsCollapsed == collapsed, "To changed shape as the send went out")
        await model.send()
        #expect(sender.calls == 1)

        sender.release()
        await first.value
        #expect(model.status == .sent)
        #expect(sender.calls == 1)
    }

    /// Each failure has its own plain message, and keeps the sheet, its text and a draft that can still be sent.
    @Test(arguments: [
        SendError.refusedAddress, .gmailRefused(status: 400, reason: nil), .needsSignIn, .noConnection, .tooLarge,
    ])
    func aFailureKeepsTheTextAndSaysWhy(_ error: SendError) async throws {
        let sender = FakeMailSender()
        sender.answer([.failure(error)])
        let drafts = DraftStore.temporary()
        let model = try model(sender: sender, drafts: drafts)
        fill(model)

        await model.send()

        #expect(model.status == .failed(ComposeModel.message(for: error)))
        #expect(model.statusMessage == ComposeModel.message(for: error))
        #expect(model.to == "ada@example.com, bruno@example.com" && model.body == "Are we still on?\nSam")
        #expect(model.isEditable && model.canSend, "Send doesn't work again after a failure")
        // A definite failure means Gmail doesn't have the mail, so the kept draft can be sent again after a relaunch.
        let kept = try #require(drafts.load())
        #expect(kept.body == "Are we still on?\nSam" && !kept.unconfirmed)
        #expect(sender.sent.isEmpty)
    }

    @Test func eachFailureHasItsOwnMessage() {
        let errors: [SendError] = [
            .noConnection, .needsSignIn, .refusedAddress, .gmailRefused(status: 400, reason: nil), .tooLarge,
            .invalidMail(.noRecipients), .invalidMail(.invalidAddress(field: "To")), .unconfirmed,
        ]
        let messages = errors.map(ComposeModel.message(for:))
        #expect(Set(messages).count == errors.count)
        #expect(ComposeModel.message(for: .refusedAddress).contains("Pick another From address"))
        #expect(ComposeModel.message(for: .needsSignIn).contains("sign in again"))
        #expect(ComposeModel.message(for: .gmailRefused(status: 400, reason: nil)).contains("Gmail refused"))
        #expect(ComposeModel.message(for: .invalidMail(.invalidAddress(field: "Cc"))).contains("in Cc"))
    }

    /// FR-23 in compose: Gmail sent the mail from another address. It has gone, so the draft goes, and the sheet
    /// stays to say which address Gmail used.
    @Test func aFromMismatchAfterTheSendIsShown() async throws {
        let sender = FakeMailSender()
        sender.answer([.success(SentMail(
            messageID: "m-sent", threadID: "t-sent", fromCheck: .differs(sentFrom: "sam@example.com")))])
        let drafts = DraftStore.temporary()
        let model = try model(sender: sender, drafts: drafts)
        fill(model)
        model.from = "sam.alias@example.com"

        await model.send()

        let message = ComposeModel.fromMismatchMessage(picked: "sam.alias@example.com", sentFrom: "sam@example.com")
        #expect(model.status == .sentFromAnother(message))
        #expect(!model.canStepAside, "A link would hide the From mismatch")
        #expect(model.statusMessage == "Sent, but Gmail sent it from sam@example.com, not sam.alias@example.com.")
        #expect(!model.canSend)
        #expect(drafts.load() == nil)
    }

    // MARK: No connection (PILLAR-D45, A)

    /// The send service's "no connection" says the mail needs a connection, sends nothing, keeps the draft, and
    /// queues nothing: only a new tap sends, and then exactly once.
    @Test func noConnectionRefusesAndKeepsTheDraftUntilANewTap() async throws {
        #expect(ComposeModel.message(for: .noConnection).contains("needs a connection"))
        let sender = FakeMailSender()
        sender.answer([.failure(.noConnection)])
        let drafts = DraftStore.temporary()
        let model = try model(sender: sender, drafts: drafts)
        fill(model)

        await model.send()
        #expect(model.statusMessage == ComposeModel.message(for: .noConnection))
        #expect(sender.sent.isEmpty)
        #expect(drafts.load()?.subject == "Lunch on Friday")
        try await Task.sleep(for: .milliseconds(200))
        #expect(sender.sent.isEmpty, "Something sent the mail on its own")

        // Back online: the next send the fake takes goes through.
        await model.send()
        #expect(model.status == .sent)
        #expect(sender.sent.count == 1)
        #expect(drafts.load() == nil)
    }

    /// A send whose outcome is unknown (the connection dropped once Gmail may have it) shows the service's result and
    /// never sends the draft again: not from this sheet, and not from the draft carried on after a relaunch.
    @Test func aLostResponseNeverSendsTheDraftTwice() async throws {
        let sender = FakeMailSender()
        sender.answer([.failure(.unconfirmed)])
        let drafts = DraftStore.temporary()
        let model = try model(sender: sender, drafts: drafts)
        fill(model)

        await model.send()
        #expect(model.status == .unconfirmed)
        #expect(model.statusMessage == ComposeModel.message(for: .unconfirmed))
        #expect(!model.canSend)
        await model.send()
        #expect(sender.sent.isEmpty, "The draft was sent again")

        let kept = try #require(drafts.load())
        #expect(kept.unconfirmed && kept.id == model.id)
        let reopened = try self.model(sender: sender, drafts: drafts, draft: kept)
        #expect(reopened.status == .unconfirmed && !reopened.canSend)
        await reopened.send()
        #expect(sender.sent.isEmpty)
    }

    /// The app killed while a send is out: Gmail may already have the mail, so the draft kept on disk opens after a
    /// relaunch as unconfirmed and can't send again.
    @Test func aDraftKeptWhileASendIsOutNeverSendsAgain() async throws {
        let held = HeldSender()
        let drafts = DraftStore.temporary()
        let model = try model(sender: held, drafts: drafts)
        fill(model)

        let first = Task { await model.send() }
        try await waitForCompose("the send to go out") { held.calls > 0 }
        #expect(model.status == .sending)
        // The kill happens here: what a relaunch finds is the file as it is now.
        let kept = try #require(drafts.load())
        #expect(kept.unconfirmed && kept.id == model.id)

        let second = FakeMailSender()
        let reopened = try self.model(sender: second, drafts: drafts, draft: kept)
        #expect(reopened.status == .unconfirmed && !reopened.canSend)
        await reopened.send()
        #expect(second.sent.isEmpty, "The draft was sent a second time")

        held.release()
        await first.value
    }

    // MARK: The draft

    @Test func everyChangeIsKeptInTheDraftAtOnce() throws {
        let drafts = DraftStore.temporary()
        let model = try model(drafts: drafts)
        #expect(drafts.load() == nil, "An empty mail was kept")

        model.to = "ada@example.com"
        #expect(drafts.load()?.to == "ada@example.com")
        model.from = "sam.alias@example.com"
        model.body = "Hello"
        #expect(drafts.load() == Draft(
            id: model.id, from: "sam.alias@example.com", to: "ada@example.com", body: "Hello",
            toChips: ["ada@example.com"], ccChips: [], bccChips: [], toEntryAt: 0))
        model.to = ""
        model.body = " \n"
        #expect(drafts.load() == nil, "A mail emptied again is still kept")
    }

    /// A kept draft opens as it was left, with its id, so its `Message-ID` stays the same.
    @Test func aKeptDraftOpensAsItWasLeft() throws {
        let drafts = DraftStore.temporary()
        let kept = Draft(
            id: UUID(), from: "sam.alias@example.com", to: "ada@example.com, ada", cc: "cleo@example.com",
            subject: "Lunch on Friday", body: "Are we still on?")
        drafts.save(kept)

        let model = try model(drafts: drafts, draft: drafts.load())
        #expect(model.id == kept.id && model.from == "sam.alias@example.com")
        #expect(model.to == "ada@example.com, ada" && model.cc == "cleo@example.com")
        #expect(model.subject == "Lunch on Friday" && model.body == "Are we still on?")
        #expect(model.status == .editing && !model.canSend)
    }

    /// A draft's From that the account may no longer send from gives way to the default.
    @Test func aDraftFromThatIsNoLongerSendableFallsBackToTheDefault() throws {
        let draft = Draft(id: UUID(), from: "sam.pending@example.com", to: "ada@example.com")
        #expect(try model(draft: draft).from == "sam@example.com")
    }

    // MARK: Replies and forwards

    /// A reply to the alias, as `ReplyRules` fills it in.
    private func aliasReply(_ kind: Draft.Kind = .reply) -> Draft {
        let original = Message(
            id: "m1", threadID: "t1", internalDate: .now, labelIDs: ["INBOX"], snippet: "",
            headers: MessageHeaders(
                subject: "Spring fair", from: EmailAddress(name: "Ada Fernsby", address: "ada@example.com"),
                to: [EmailAddress(address: "sam.alias@example.com")], rfc822MessageID: "<m1@mail.example.com>"))
        let text = "Are we on?"
        return ReplyRules.draft(
            kind, to: original, parts: [MessagePart(partID: "0", mimeType: "text/plain", text: text, size: 10)],
            addresses: [ComposeFixture.primary, ComposeFixture.alias])
    }

    /// FR-22: a reply opens with the From its rules picked and the cursor in the body.
    @Test func fr22AReplyOpensFromTheAliasWithTheCursorInItsBody() throws {
        let model = try model(prefilled: aliasReply())
        #expect(model.from == "sam.alias@example.com")
        #expect(model.openingField == .body)
        #expect(model.canSend)
        let forward = try self.model(prefilled: aliasReply(.forward))
        #expect(forward.openingField == .to)
        #expect(!forward.canSend, "A forward with no recipient can be sent")
        #expect(try self.model().openingField == .to, "A new mail opens in To")
    }

    /// PILLAR-204: Next goes to the next field that shows, for every combination of Cc, Bcc and the subject.
    @Test func nextSkipsTheHiddenFields() {
        typealias F = ComposeModel.Field
        // (cc, bcc, subject shown) -> where Next goes from To, Cc, Bcc and Subject.
        let cases: [(Bool, Bool, Bool, F, F, F, F)] = [
            (true, true, true, .cc, .bcc, .subject, .body),
            (true, true, false, .cc, .bcc, .body, .body),
            (true, false, true, .cc, .subject, .subject, .body),
            (true, false, false, .cc, .body, .body, .body),
            (false, true, true, .bcc, .bcc, .subject, .body),
            (false, true, false, .bcc, .bcc, .body, .body),
            (false, false, true, .subject, .subject, .subject, .body),
            (false, false, false, .body, .body, .body, .body),
        ]
        for (cc, bcc, subject, fromTo, fromCc, fromBcc, fromSubject) in cases {
            var showing: Set<F> = [.to, .body]
            if cc { showing.insert(.cc) }
            if bcc { showing.insert(.bcc) }
            if subject { showing.insert(.subject) }
            #expect(ComposeModel.nextField(after: .to, showing: showing) == fromTo)
            if cc { #expect(ComposeModel.nextField(after: .cc, showing: showing) == fromCc) }
            if bcc { #expect(ComposeModel.nextField(after: .bcc, showing: showing) == fromBcc) }
            if subject { #expect(ComposeModel.nextField(after: .subject, showing: showing) == fromSubject) }
            #expect(ComposeModel.nextField(after: .body, showing: showing) == .body)
        }
    }

    /// PILLAR-333: the subject wraps, so Return would type a line break: a single one typed is the Next key and
    /// puts nothing in, wherever the cursor is and whatever it selects; a paste's line breaks become spaces.
    @Test func aLineBreakTypedInTheSubjectIsTheNextKey() {
        #expect(ComposeModel.subjectInput(old: "Lunch", new: "Lunch") == nil)
        #expect(ComposeModel.subjectInput(old: "Lunch", new: "Lunch!") == nil)
        #expect(ComposeModel.subjectInput(old: "Lunch", new: "Lunch\n")! == ("Lunch", true))
        #expect(ComposeModel.subjectInput(old: "Lunch", new: "Lun\nch")! == ("Lunch", true))
        #expect(ComposeModel.subjectInput(old: "", new: "\n")! == ("", true))
        // PILLAR-333 review: Return over a selection keeps it, and text sent with the line break is kept.
        #expect(ComposeModel.subjectInput(old: "Lunch Friday", new: "Lunch \n")! == ("Lunch Friday", true))
        #expect(ComposeModel.subjectInput(old: "", new: "Lunch\n")! == ("Lunch", true))
        #expect(ComposeModel.subjectInput(old: "Lunch Friday", new: "Lunch Sat\n")! == ("Lunch Sat", true))
        #expect(ComposeModel.subjectInput(old: "Lunch", new: "Lunch on\nFriday\r\n")! == ("Lunch on Friday", false))
        #expect(ComposeModel.subjectInput(old: "", new: "Spring\n\nfair")! == ("Spring fair", false))
    }

    /// PILLAR-204: Return in To is the Next key and puts nothing in; a paste keeps its addresses apart.
    @Test func aLoneLineBreakInToIsTheNextKey() {
        #expect(ComposeModel.recipientInput("\n") == .next)
        #expect(ComposeModel.recipientInput("\r\n") == .next)
        #expect(ComposeModel.recipientInput("a") == .asTyped)
        #expect(ComposeModel.recipientInput("ada@example.com, bruno@example.com") == .asTyped)
        let pasted = ComposeModel.recipientInput("ada@example.com\nbruno@example.com\n cleo@example.com \n")
        #expect(pasted == .insert("ada@example.com, bruno@example.com, cleo@example.com"))
        #expect(ComposeModel.recipientInput("ada@example.com\n") == .insert("ada@example.com"))
    }

    /// PILLAR-204: a kept draft of a new mail opens with no field chosen, as before; a new mail opens in To.
    @Test func aKeptDraftOfANewMailOpensWithNoFieldChosen() throws {
        let store = try MailStore.inMemory()
        let draft = Draft(id: UUID())
        let model = ComposeModel(
            store: store, sender: FakeMailSender(), drafts: DraftStore.temporary(), cache: FakeAttachmentCache(),
            draft: draft)
        #expect(model.openingField == nil)
        #expect(try self.model().openingField == .to)
    }

    /// PILLAR-204: with Cc and Bcc closed, Next in To goes to the subject, and from there to the message.
    @Test func nextFollowsTheRowsTheSheetShows() throws {
        let model = try self.model()
        #expect(model.nextField(after: .to) == .subject)
        #expect(model.nextField(after: .subject) == .body)
        model.toggleCopyFields()
        #expect(model.nextField(after: .to) == .cc)
        #expect(model.nextField(after: .cc) == .bcc)
        #expect(model.nextField(after: .bcc) == .subject)
    }

    /// FR-22: a reply opened before the first send-as listing still goes from the alias once the listing lands.
    @Test func fr22AReplyOpenedBeforeTheListingGoesFromTheAliasOnceItLands() async throws {
        let store = try MailStore.inMemory()
        let original = Message(
            id: "m1", threadID: "t1", internalDate: .now, labelIDs: ["INBOX"], snippet: "",
            headers: MessageHeaders(
                subject: "Spring fair", from: EmailAddress(address: "ada@example.com"),
                to: [EmailAddress(address: "sam.alias@example.com")]))
        let draft = ReplyRules.draft(.reply, to: original, parts: [], addresses: [])
        #expect(draft.from == nil)
        let drafts = DraftStore.temporary()
        let model = ComposeModel(
            store: store, sender: FakeMailSender(), drafts: drafts, cache: FakeAttachmentCache(), prefilled: draft,
            pickFrom: { ReplyRules.from(original, addresses: $0) })
        try store.replaceSendAs([ComposeFixture.primary, ComposeFixture.alias])
        try await waitForCompose("the send-as addresses") { !model.addresses.isEmpty }
        #expect(model.from == "sam.alias@example.com")
        // The rule's pick is no change of Kyle's: the reply is still as it opened, so it isn't kept or asked about.
        #expect(!model.hasContent, "The late From pick reads as an edit")
        #expect(drafts.load() == nil, "The late From pick kept an untouched reply")
        model.body = "Yes."
        #expect(model.hasContent)
    }

    /// Another mail's kept draft: a reply's late From pick finds nothing worth keeping of its own, and deletes only
    /// its own draft, never the one kept beside it (decision 0062).
    @Test func aReplyNeverDeletesAnotherMailsKeptDraft() async throws {
        let store = try MailStore.inMemory()
        let drafts = DraftStore.temporary()
        var kept = Draft(id: UUID())
        kept.to = "dev@example.com"
        drafts.save(kept)
        let original = lateListingOriginal()
        let model = ComposeModel(
            store: store, sender: FakeMailSender(), drafts: drafts, cache: FakeAttachmentCache(),
            prefilled: ReplyRules.draft(.reply, to: original, parts: [], addresses: []),
            pickFrom: { ReplyRules.from(original, addresses: $0) })
        #expect(drafts.load()?.to == "dev@example.com")
        try store.replaceSendAs([ComposeFixture.primary, ComposeFixture.alias])
        try await waitForCompose("the send-as addresses") { !model.addresses.isEmpty }
        #expect(model.from == "sam.alias@example.com")
        #expect(drafts.load()?.to == "dev@example.com", "The reply deleted the kept draft")
        try model.discard()
        #expect(drafts.load()?.to == "dev@example.com", "Discard deleted another mail's draft")
    }

    /// Decision 0062: a reply waiting behind "Carry on with your unsent mail?", or left by the dialog dismissed with
    /// no choice, builds no compose sheet, so a send-as listing landing meanwhile leaves the kept draft alone.
    /// Continue Draft then opens it, and Discard Draft opens the reply.
    @Test func theDraftOfferDescribesAnUnknownSendOutcome() {
        #expect(DraftOffer.title(unconfirmed: true) == "This mail may have been sent. Continue draft?")
        #expect(DraftOffer.title(unconfirmed: false) == "Carry on with your unsent mail?")
    }

    @Test func aReplyWaitingOnTheDraftOfferLeavesTheKeptDraftAlone() async throws {
        let store = try MailStore.inMemory()
        let drafts = DraftStore.temporary()
        let opener = ComposeOpener(store: store, drafts: drafts)
        var kept = Draft(id: UUID())
        kept.to = "dev@example.com"
        drafts.save(kept)
        let offer = DraftOffer(reply: (.reply, ThreadMessage(message: lateListingOriginal(), bodyParts: [])))
        try store.replaceSendAs([ComposeFixture.primary, ComposeFixture.alias])
        try await Task.sleep(for: .milliseconds(200))
        #expect(drafts.load()?.to == "dev@example.com", "A waiting reply deleted the kept draft")
        // Dismissed with no choice: a later listing without the alias finds no reply to change either.
        try store.replaceSendAs([ComposeFixture.primary])
        try await Task.sleep(for: .milliseconds(200))
        #expect(drafts.load()?.to == "dev@example.com", "A dismissed reply deleted the kept draft")

        try store.replaceSendAs([ComposeFixture.primary, ComposeFixture.alias])
        try await Task.sleep(for: .milliseconds(200))
        let continued = offer.continueDraft(with: opener)
        #expect(continued.id == kept.id)
        #expect(continued.to == "dev@example.com")
        let reply = try offer.discardDraft(with: opener)
        #expect(reply.to == "ada@example.com")
        #expect(reply.from == "sam.alias@example.com")
        #expect(drafts.load() == nil)
    }

    /// A mail to the alias, opened as a reply before any send-as listing.
    private func lateListingOriginal() -> Message {
        Message(
            id: "m1", threadID: "t1", internalDate: .now, labelIDs: ["INBOX"], snippet: "",
            headers: MessageHeaders(
                subject: "Spring fair", from: EmailAddress(address: "ada@example.com"),
                to: [EmailAddress(address: "sam.alias@example.com")]))
    }

    /// A reply as it opened isn't kept or asked about; once changed it is, and changed back it isn't again.
    @Test func anUntouchedReplyIsNotKept() throws {
        let drafts = DraftStore.temporary()
        let model = try model(drafts: drafts, prefilled: aliasReply())
        #expect(!model.hasContent)
        #expect(drafts.load() == nil)
        let opened = model.body
        model.body = "Yes." + opened
        #expect(model.hasContent)
        #expect(drafts.load()?.threading?.threadID == "t1")
        model.body = opened
        #expect(!model.hasContent)
        #expect(drafts.load() == nil)
    }

    /// FR-24: a reply goes into its thread with its threading headers; a forward into none, with none.
    @Test func fr24AReplySendsIntoItsThreadAndAForwardIntoNone() async throws {
        let sender = FakeMailSender()
        let reply = try model(sender: sender, prefilled: aliasReply())
        await reply.send()
        let forward = try model(sender: sender, prefilled: aliasReply(.forward))
        forward.to = "dev@example.com"
        await forward.send()

        #expect(sender.sent.map(\.threadID) == ["t1", nil])
        #expect(sender.sent[0].mail.inReplyTo == "<m1@mail.example.com>")
        #expect(sender.sent[0].mail.references == ["<m1@mail.example.com>"])
        #expect(sender.sent[0].mail.from.address == "sam.alias@example.com")
        #expect(sender.sent[1].mail.inReplyTo == nil)
        #expect(sender.sent[1].mail.references.isEmpty)
        #expect(sender.sent[1].mail.subject == "Fwd: Spring fair")
    }

    /// PILLAR-D45, A: offline a reply is refused and kept with its thread, and the kept draft sends into it later.
    /// A reply sent as it opened counts as written once the send is refused: Cancel asks before it drops the draft,
    /// and the sheet can't be swiped away.
    @Test func anOfflineReplyIsKeptWithItsThreadAndSentIntoItLater() async throws {
        let sender = FakeMailSender()
        sender.answer([.failure(.noConnection)])
        let drafts = DraftStore.temporary()
        let reply = try model(sender: sender, drafts: drafts, prefilled: aliasReply())
        #expect(!reply.hasContent)
        await reply.send()
        #expect(reply.status == .failed(ComposeModel.message(for: .noConnection)))
        #expect(reply.hasContent, "An unchanged reply refused offline reads as empty, so Cancel drops its draft")
        let kept = try #require(drafts.load())
        #expect(kept.kind == .reply)
        #expect(kept.threading?.threadID == "t1")

        let again = try model(sender: sender, drafts: drafts, draft: kept)
        #expect(again.hasContent, "A kept reply closes without asking")
        await again.send()
        #expect(again.status == .sent)
        #expect(sender.sent.map(\.threadID) == ["t1"])
        #expect(sender.sent[0].mail.inReplyTo == "<m1@mail.example.com>")
    }

    // MARK: The To summary and a reply's subject (PILLAR-203)

    /// The summary names the first recipient, by the name the lookup knows or else its address, and counts the others.
    @Test func theSummaryNamesTheFirstRecipientAndCountsTheOthers() {
        let none: (String) -> String? = { _ in nil }
        let known: (String) -> String? = { $0 == "maya@example.com" ? "Maya Chen" : nil }
        let five = "maya@example.com, b@example.com, c@example.com; d@example.com e@example.com"
        #expect(ComposeModel.summary(of: ComposeModel.entries(""), name: known) == "")
        #expect(ComposeModel.summary(of: ComposeModel.entries("maya@example.com"), name: none) == "maya@example.com")
        #expect(ComposeModel.summary(of: ComposeModel.entries("maya@example.com"), name: known) == "Maya Chen")
        #expect(ComposeModel.summary(of: ComposeModel.entries("maya@example.com, b@example.com"), name: none) == "maya@example.com +1")
        #expect(ComposeModel.summary(of: ComposeModel.entries("maya@example.com, b@example.com"), name: known) == "Maya Chen +1")
        #expect(ComposeModel.summary(of: ComposeModel.entries(five), name: known) == "Maya Chen +4")
        #expect(ComposeModel.summary(of: ComposeModel.entries(five), name: none) == "maya@example.com +4")
        #expect(ComposeModel.summary(of: ComposeModel.entries("b@example.com, maya@example.com"), name: known) == "b@example.com +1")
    }

    /// PILLAR-208 (criterion 9): the model's summary reads its chips and the names the local lookup knows for them,
    /// the same names the chips show: a recipient known from stored mail is summarised by name, and one with no known
    /// name by its address. VoiceOver's value is every address.
    @Test func theModelSummaryUsesTheNamesFromStoredMail() async throws {
        let maya = RecipientSuggestion(name: "Maya Chen", address: "maya@example.com")
        let model = try model(suggest: { $0 == "maya@example.com" ? [maya] : [] })
        model.to = "a@example.com, maya@example.com, "
        try await waitForCompose("the name of the chip's address") { model.name(for: "maya@example.com") != nil }
        #expect(model.toSummary == "a@example.com +1", "An address with no known name isn't shown as itself")
        model.to = "maya@example.com, a@example.com, b@example.com, c@example.com"
        model.commitEntry(.to)
        #expect(model.toSummary == "Maya Chen +3")
        #expect(model.toAddresses == "maya@example.com, a@example.com, b@example.com, c@example.com")
    }

    /// To collapses once it has a recipient and no recipient field has the cursor; a tap expands it until the cursor
    /// leaves the recipient fields; an entry that isn't an address keeps it expanded.
    @Test func toCollapsesWhileNoRecipientFieldHasTheCursor() throws {
        let model = try model()
        #expect(!model.toIsCollapsed, "An empty To collapsed")
        model.to = "ada@example.com, bruno@example.com"
        #expect(model.toIsCollapsed)
        model.focusMoved(to: .to)
        #expect(!model.toIsCollapsed, "To collapsed under the cursor")
        model.focusMoved(to: .cc)
        #expect(!model.toIsCollapsed, "To collapsed while Cc had the cursor")
        model.focusMoved(to: .body)
        #expect(model.toIsCollapsed, "To stayed expanded once the cursor left")

        model.expandTo()
        #expect(!model.toIsCollapsed)
        model.focusMoved(to: .to)
        #expect(!model.toIsCollapsed)
        model.focusMoved(to: .subject)
        #expect(model.toIsCollapsed, "To stayed expanded after the cursor left the recipient fields")

        model.to = "ada@example.com, bruno"
        model.focusMoved(to: .body)
        #expect(!model.toIsCollapsed, "A summary hid an entry that isn't an address")
        model.to = "ada@example.com"
        #expect(model.toIsCollapsed)
        // An invalid entry in Cc doesn't expand To: Cc stays open with its own error line.
        model.cc = "oops"
        #expect(model.isShown(.cc) && model.toIsCollapsed)
    }

    /// A mail that can no longer change shows every recipient.
    @Test func toStaysExpandedWhileTheMailCantBeEdited() throws {
        let model = try model(draft: Draft(id: UUID(), to: "ada@example.com", unconfirmed: true))
        #expect(!model.isEditable && !model.toIsCollapsed)
    }

    /// PILLAR-211: a draft of each kind, kept and read back from the draft file, reopens in the Focus layout with the
    /// cursor where its kind puts it: a reply in its message, at the start above the quote, with To as its summary and
    /// the subject collapsed; a forward in To, with its subject row and the original's attachment; a new mail with no
    /// field chosen (`openingField`), To as its summary and the subject row showing.
    @Test func aKeptDraftOfEachKindReopensWhereItsKindPutsTheCursor() throws {
        let original = Message(
            id: "m1", threadID: "t1", internalDate: .now, labelIDs: ["INBOX"], snippet: "",
            headers: MessageHeaders(
                subject: "Spring fair", from: EmailAddress(name: "Ada Fernsby", address: "ada@example.com"),
                to: [EmailAddress(address: "sam.alias@example.com")], rfc822MessageID: "<m1@mail.example.com>"))
        let parts = [
            MessagePart(partID: "0", mimeType: "text/plain", text: "Are we on?", size: 10),
            MessagePart(partID: "1", mimeType: "application/pdf", filename: "plan.pdf", attachmentID: "att-1", size: 9),
        ]
        let addresses = [ComposeFixture.primary, ComposeFixture.alias]
        var reply = ReplyRules.draft(.reply, to: original, parts: parts, addresses: addresses)
        reply.body = "See you there." + reply.body
        var forward = ReplyRules.draft(.forward, to: original, parts: parts, addresses: addresses)
        forward.to = "dev@example.com"
        let new = Draft(id: UUID(), to: "dev@example.com", subject: "Lunch", body: "Friday?")

        for (draft, field) in [(reply, ComposeModel.Field.body), (forward, .to), (new, nil)] {
            let drafts = DraftStore.temporary()
            drafts.save(draft)
            let kept = try #require(drafts.load(), "The \(String(describing: draft.kind)) wasn't kept")
            let model = try model(drafts: drafts, draft: kept)
            #expect(model.isKeptDraft)
            #expect(model.kind == draft.kind)
            #expect(model.openingField == field, "A kept \(String(describing: draft.kind)) opens in \(String(describing: model.openingField))")
            #expect(model.body == draft.body)
            #expect(model.to == draft.to)
            #expect(model.attachments == draft.attachments)
            // A kept forward with recipients is collapsed until the cursor goes to To, which the view does first.
            if draft.kind == .forward {
                #expect(model.toIsCollapsed, "A kept forward's To wasn't its summary before the cursor went to it")
            }
            model.focusMoved(to: field)
            switch draft.kind {
            case .reply, .replyAll:
                #expect(model.from == "sam.alias@example.com")
                #expect(model.toIsCollapsed && model.toSummary == "ada@example.com")
                #expect(!model.isShown(.subject), "A kept reply reopened with its subject row")
                #expect(model.body.hasPrefix("See you there.\n\nOn "))
            case .forward:
                #expect(!model.toIsCollapsed, "A kept forward reopened with To collapsed under the cursor")
                #expect(model.isShown(.subject))
                #expect(model.attachments.map(\.filename) == ["plan.pdf"])
            case nil:
                #expect(model.toIsCollapsed && model.toSummary == "dev@example.com")
                #expect(model.isShown(.subject))
            }
        }
    }

    /// A new mail and a forward always show the subject. A reply and a reply all show it only with To expanded, and
    /// a subject with the cursor never hides.
    @Test func theSubjectRowShowsPerKind() throws {
        let new = try model()
        new.to = "ada@example.com"
        #expect(new.toIsCollapsed && new.isShown(.subject))
        let forward = try model(prefilled: aliasReply(.forward))
        forward.to = "ada@example.com"
        #expect(forward.toIsCollapsed && forward.isShown(.subject))

        for kind in [Draft.Kind.reply, .replyAll] {
            let reply = try model(prefilled: aliasReply(kind))
            #expect(reply.toIsCollapsed, "A reply opened with To expanded")
            #expect(!reply.isShown(.subject), "A \(kind) opened with its subject row")
            reply.expandTo()
            #expect(reply.isShown(.subject))
            reply.focusMoved(to: .to)
            #expect(reply.isShown(.subject))
            reply.focusMoved(to: .subject)
            #expect(reply.isShown(.subject), "The subject hid under the cursor")
            reply.focusMoved(to: .body)
            #expect(!reply.isShown(.subject), "The subject stayed once To collapsed")
        }
    }

    /// A kept draft opens as its kind does.
    @Test func aKeptReplyDraftOpensWithItsSubjectCollapsed() throws {
        var draft = aliasReply(.reply)
        draft.id = UUID()
        let model = try model(draft: draft)
        #expect(model.kind == .reply)
        #expect(model.toIsCollapsed && !model.isShown(.subject))
    }

    // MARK: Cc and Bcc (the Focus layout, decision 0090)

    /// A new mail shows To, the subject and the message, with Cc and Bcc closed and the control reading "Cc/Bcc". A
    /// tap opens both rows; they close again once both are empty and neither has the cursor, and not before.
    @Test func ccAndBccOpenOnATapAndCloseOnceEmptyWithoutTheCursor() throws {
        let model = try model()
        #expect(!model.showsCopyFields)
        #expect([ComposeModel.Field.to, .subject, .body].allSatisfy(model.isShown))
        #expect(!model.isShown(.cc) && !model.isShown(.bcc))
        #expect(model.copyIndicator == "Cc/Bcc")

        model.toggleCopyFields()
        #expect(model.isShown(.cc) && model.isShown(.bcc))
        model.focusMoved(to: .cc)
        model.focusMoved(to: .bcc)
        #expect(model.isShown(.cc) && model.isShown(.bcc), "The rows closed while one had the cursor")
        model.focusMoved(to: .subject)
        #expect(!model.isShown(.cc) && !model.isShown(.bcc), "Empty rows stayed open with the cursor elsewhere")

        // With an address in one, moving the cursor away leaves them open; a second tap closes them.
        model.toggleCopyFields()
        model.cc = "cleo@example.com"
        model.focusMoved(to: .body)
        #expect(model.isShown(.cc) && model.isShown(.bcc))
        model.focusMoved(to: nil)
        #expect(model.isShown(.cc))
        model.toggleCopyFields()
        #expect(!model.isShown(.cc) && !model.isShown(.bcc))
        #expect(model.copyIndicator == "Cc 1")
        #expect(model.cc == "cleo@example.com", "Closing the rows changed what they hold")
    }

    /// The control reads which of Cc and Bcc hold addresses and how many.
    @Test func theCcBccIndicatorReadsWhichHoldAddressesAndHowMany() throws {
        let model = try model()
        model.cc = "cleo@example.com, dev@example.com"
        #expect(model.copyIndicator == "Cc 2")
        model.bcc = "eli@example.com"
        #expect(model.copyIndicator == "Cc 2, Bcc 1")
        model.cc = ""
        #expect(model.copyIndicator == "Bcc 1")
        model.bcc = "  "
        #expect(model.copyIndicator == "Cc/Bcc", "Spaces count as an address")
    }

    /// A kept draft with Cc and Bcc filled opens with the rows closed, the control saying what they hold.
    @Test func aDraftWithCcAndBccOpensClosedAndSaysWhatTheyHold() throws {
        let draft = Draft(id: UUID(), to: "ada@example.com", cc: "cleo@example.com", bcc: "dev@example.com")
        let model = try model(draft: draft)
        #expect(!model.showsCopyFields)
        #expect(!model.isShown(.cc) && !model.isShown(.bcc))
        #expect(model.copyIndicator == "Cc 1, Bcc 1")
    }

    /// A field with an entry that isn't an address shows whatever the control says, so its "Not an address" line is
    /// never hidden; the other stays closed.
    @Test func aFieldWithAnEntryThatIsNotAnAddressIsNeverHidden() throws {
        let model = try model()
        model.bcc = "dev@"
        #expect(model.isShown(.bcc), "A Bcc with an entry that isn't an address is hidden")
        #expect(!model.isShown(.cc))
        model.toggleCopyFields()
        model.toggleCopyFields()
        model.focusMoved(to: .body)
        #expect(model.isShown(.bcc), "Closing the rows hid the Bcc with an entry that isn't an address")
        model.bcc = "dev@example.com"
        #expect(!model.isShown(.bcc), "A valid Bcc stays shown with the rows closed")
        #expect(model.copyIndicator == "Bcc 1")
    }

    /// A row shown only for an entry that isn't an address stays while the cursor is in it, as that entry is
    /// corrected or cleared, and hides once the cursor leaves it empty.
    @Test func aRowShownForAnInvalidEntryStaysWhileItHasTheCursor() throws {
        let model = try model()
        model.bcc = "dev@"
        model.focusMoved(to: .bcc)
        model.bcc = "dev@example.com"
        #expect(model.isShown(.bcc), "Correcting the entry hid the Bcc with the cursor in it")
        model.bcc = ""
        #expect(model.isShown(.bcc), "Clearing the entry hid the Bcc with the cursor in it")
        model.focusMoved(to: .body)
        #expect(!model.isShown(.bcc), "The empty Bcc stayed with the cursor elsewhere")
        #expect(!model.isShown(.cc))
    }

    /// A row with the cursor is never hidden, however the rows close: here the Cc/Bcc control closes them while the
    /// cursor is already in a Bcc with an entry that isn't an address, so the cursor doesn't move. Correcting or
    /// clearing that entry keeps the row; it hides once the cursor leaves.
    @Test func aRowWithTheCursorStaysWhenTheControlClosesTheRowsAroundIt() throws {
        let model = try model()
        model.toggleCopyFields()
        model.focusMoved(to: .bcc)
        model.bcc = "dev@"
        model.toggleCopyFields()
        #expect(model.staysWithoutCursor(.bcc), "The control would move the cursor out of the invalid Bcc")
        #expect(!model.isShown(.cc), "The control left the empty Cc open")
        model.bcc = "dev@example.com"
        #expect(model.isShown(.bcc), "Correcting the entry hid the Bcc with the cursor in it")
        model.bcc = ""
        #expect(model.isShown(.bcc), "Clearing the entry hid the Bcc with the cursor in it")
        model.focusMoved(to: .subject)
        #expect(!model.isShown(.bcc) && !model.isShown(.cc), "The empty Bcc stayed with the cursor elsewhere")
    }

    /// A valid Cc with the cursor still closes with the control: the sheet moves the cursor out of it, as
    /// `staysWithoutCursor(_:)` is false, and the row hides once the cursor has moved.
    @Test func theControlClosesAValidCcWithTheCursor() throws {
        let model = try model()
        model.toggleCopyFields()
        model.focusMoved(to: .cc)
        model.cc = "cleo@example.com"
        model.toggleCopyFields()
        #expect(!model.staysWithoutCursor(.cc) && !model.staysWithoutCursor(.bcc))
        #expect(model.isShown(.cc), "The Cc row went before the cursor left it")
        model.focusMoved(to: .to)
        #expect(!model.isShown(.cc) && !model.isShown(.bcc))
        #expect(model.copyIndicator == "Cc 1")
    }

    /// While the sheet can't be edited the Cc/Bcc control can't be tapped, so a filled Cc or Bcc shows read-only, as
    /// for a kept draft that opens unconfirmed; an empty one stays closed.
    @Test func aFilledCcShowsWhileTheSheetCanNotBeEdited() throws {
        let draft = Draft(id: UUID(), to: "ada@example.com", cc: "cleo@example.com", subject: "Hi", unconfirmed: true)
        let model = try model(draft: draft)
        #expect(!model.isEditable && !model.showsCopyFields)
        #expect(model.isShown(.cc), "The filled Cc is hidden with no way to open it")
        #expect(!model.isShown(.bcc), "The empty Bcc shows")
    }

    // MARK: Pasted lists and duplicates (PILLAR-209)

    /// Criterion 1: every separator and form, in order, with a name that holds a comma inside quotes.
    @Test func aPastedListSplitsOnEverySeparatorAndReadsEveryForm() {
        func parse(_ text: String) -> [String] {
            ComposeModel.pastedRecipients(text).map { $0.text + ($0.name.map { " (\($0))" } ?? "") }
        }
        let three = ["a@example.com", "b@example.com", "c@example.com"]
        #expect(parse("a@example.com, b@example.com, c@example.com") == three)
        #expect(parse("a@example.com; b@example.com;c@example.com") == three)
        #expect(parse("a@example.com b@example.com   c@example.com") == three)
        #expect(parse("a@example.com\nb@example.com\r\nc@example.com\n") == three)
        #expect(parse(" a@example.com ,;\n b@example.com\tc@example.com ") == three)
        #expect(parse("Maya Chen <maya@example.com>") == ["maya@example.com (Maya Chen)"])
        #expect(parse("\"Maya Chen\" <maya@example.com>") == ["maya@example.com (Maya Chen)"])
        #expect(parse("\"Chen, Maya\" <maya@example.com>, b@example.com") == ["maya@example.com (Chen, Maya)", "b@example.com"])
        #expect(parse("\"Chen; Maya Q.\" <maya@example.com>; Ada <ada@example.com>\nc@example.com")
                == ["maya@example.com (Chen; Maya Q.)", "ada@example.com (Ada)", "c@example.com"])
        #expect(parse("<maya@example.com> b@example.com") == ["maya@example.com", "b@example.com"])
        #expect(parse("maya@example.com Bruno <bruno@example.com>") == ["maya@example.com", "bruno@example.com (Bruno)"])
        #expect(parse("maya@example.com \"Bruno\" <bruno@example.com>") == ["maya@example.com", "bruno@example.com (Bruno)"])
        #expect(parse("") == [])
        #expect(parse(" ,; \n") == [])
    }

    /// PILLAR-333: a quoted name may hold `<` and `>` when its address follows in angle brackets. An unclosed quote
    /// still doesn't take in the next entry's address (`aPastedEntryThatIsNoAddressIsKeptAsPasted`).
    @Test func aQuotedNameWithAngleBracketsIsOneNamedEntry() {
        #expect(ComposeModel.pastedRecipients("\"Chen <work>\" <maya@example.com>")
                == [.init(text: "maya@example.com", name: "Chen <work>")])
        #expect(ComposeModel.pastedRecipients("\"Chen > Maya\" <maya@example.com>, b@example.com")
                == [.init(text: "maya@example.com", name: "Chen > Maya"), .init(text: "b@example.com", name: nil)])
    }

    /// Criterion 2: text that isn't an address is kept as pasted, and the entries around it are unharmed.
    @Test func aPastedEntryThatIsNoAddressIsKeptAsPasted() {
        func texts(_ text: String) -> [String] { ComposeModel.pastedRecipients(text).map(\.text) }
        #expect(texts("a@example.com, not-an-address, b@example.com") == ["a@example.com", "not-an-address", "b@example.com"])
        #expect(texts("Maya <maya-at-example>, b@example.com") == ["Maya <maya-at-example>", "b@example.com"])
        #expect(texts("\"Chen, Maya\" <nope>") == ["\"Chen, Maya\" <nope>"])
        #expect(texts("a@example.com <unclosed, b@example.com") == ["a@example.com", "<unclosed", "b@example.com"])
        #expect(texts("\"open, b@example.com") == ["\"open", "b@example.com"])
        #expect(texts("Maya <maya@example.com, Bruno <bruno@example.com>") == ["Maya <maya@example.com", "bruno@example.com"])
        #expect(texts("Maya <maya@example.com Bruno <bruno@example.com>") == ["Maya <maya@example.com", "bruno@example.com"])
        #expect(texts("a@example.com, x <oops, c@example.com, Dora <dora@example.com>")
                == ["a@example.com", "x <oops", "c@example.com", "dora@example.com"])
        #expect(ComposeModel.pastedRecipients("\"Chen, Maya <maya@example.com>, \"Bruno\" <bruno@example.com>")
                == [.init(text: "\"Chen, Maya <maya@example.com>", name: nil), .init(text: "bruno@example.com", name: "Bruno")])
        #expect(texts("a@example.com, \"Bruno") == ["a@example.com", "\"Bruno"])
    }

    @Test func aPastedListBecomesChipsInOrderWithItsNamesAndKeepsAMalformedEntryWithSendOff() throws {
        let model = try model()
        model.subject = "Hi"
        model.setEntry(.to, "\"Chen, Maya\" <maya@example.com>, oops, may@example.com", pasted: true)
        #expect(model.list(.to).chips.map(\.text) == ["maya@example.com", "oops", "may@example.com"])
        #expect(model.list(.to).entry.isEmpty)
        #expect(model.name(for: "maya@example.com") == "Chen, Maya")
        #expect(model.chipLabel(model.list(.to).chips[0]) == "Chen, Maya")
        #expect(model.invalidRecipients(.to) == ["oops"])
        #expect(!model.canSend, "Send is on with a malformed entry")
        #expect(model.notice == nil)
        let bad = model.list(.to).chips[1].id
        model.removeChip(.to, bad)
        #expect(model.canSend)
        #expect(model.to == "maya@example.com, may@example.com")
    }

    /// Criterion 3: no address twice, ignoring case, typed or pasted, in a field or across fields.
    @Test func noAddressIsInTheMailTwice() throws {
        let model = try model()
        // Typed, in the same field: the second one, in other case, isn't added.
        model.setEntry(.to, "maya@example.com, ")
        #expect(model.notice == nil)
        model.setEntry(.to, "MAYA@example.com ")
        #expect(model.list(.to).chips.map(\.text) == ["maya@example.com"])
        #expect(model.notice == .init(field: .to, text: "MAYA@example.com is already in To"))
        // The message goes when the entry next changes.
        model.setEntry(.to, "m")
        #expect(model.notice == nil)
        model.setEntry(.to, "")
        // Across fields: Cc refuses To's address, and says where it is.
        model.setEntry(.cc, "Maya@Example.com,")
        #expect(model.list(.cc).chips.isEmpty)
        #expect(model.notice == .init(field: .cc, text: "Maya@Example.com is already in To"))
        model.setEntry(.bcc, "ada@example.com,")
        model.setEntry(.cc, "ada@example.com,")
        #expect(model.notice == .init(field: .cc, text: "ada@example.com is already in Bcc"))
        #expect(model.list(.cc).chips.isEmpty)
        // Not an error: Send isn't off for it.
        model.subject = "Hi"
        #expect(model.canSend)
        // An entry committed by Return or the cursor leaving is refused the same.
        model.setEntry(.cc, "maya@example.com")
        model.commitEntry(.cc)
        #expect(model.list(.cc).chips.isEmpty && model.list(.cc).entry.isEmpty)
        #expect(model.notice?.text == "maya@example.com is already in To")
        // Pasted: the duplicate and the repeat inside the paste are refused, the rest are added.
        model.setEntry(.cc, "cleo@example.com, maya@example.com\nCLEO@example.com\nbruno@example.com", pasted: true)
        #expect(model.list(.cc).chips.map(\.text) == ["cleo@example.com", "bruno@example.com"])
        #expect(model.notice == .init(field: .cc, text: "maya@example.com is already in To"))
        #expect(model.name(for: "maya@example.com") == nil)
        model.removeChip(.cc, model.list(.cc).chips[0].id)
        #expect(model.notice == nil)
        // A paste that repeats an address keeps the name given with its first entry.
        model.setEntry(.bcc, "\"Dora Diaz\" <dora@example.com>, DORA@example.com", pasted: true)
        #expect(model.list(.bcc).chips.map(\.text) == ["ada@example.com", "dora@example.com"])
        #expect(model.name(for: "dora@example.com") == "Dora Diaz")
        // Editing a chip commits the entry the same: a duplicate typed as the entry is refused.
        model.setEntry(.cc, "MAYA@example.com")
        let bruno = model.list(.cc).chips[0].id
        model.tapChip(.cc, bruno)
        model.tapChip(.cc, bruno)
        #expect(model.list(.cc).chips.isEmpty && model.list(.cc).entry == "bruno@example.com")
        #expect(model.notice?.text == "MAYA@example.com is already in To")
    }

    /// Criterion 3: a draft that already holds a duplicate, as a reply all can, opens as it is with no message.
    @Test func aDraftWithADuplicateOpensAsItIsWithNoMessage() throws {
        let draft = Draft(
            id: UUID(), to: "maya@example.com, MAYA@example.com", cc: "maya@example.com", subject: "Hi")
        let model = try model(draft: draft)
        #expect(model.list(.to).chips.map(\.text) == ["maya@example.com", "MAYA@example.com"])
        #expect(model.list(.cc).chips.map(\.text) == ["maya@example.com"])
        #expect(model.notice == nil)
        #expect(model.to == "maya@example.com, MAYA@example.com")
    }

    /// Criterion 4: the people suggested leave out addresses already in the mail, in any field.
    @Test func suggestionsLeaveOutAddressesAlreadyInTheMail() async throws {
        let maya = RecipientSuggestion(name: "Maya Chen", address: "maya@example.com")
        let may = RecipientSuggestion(name: "May Patel", address: "may@example.com")
        let mark = RecipientSuggestion(name: "Mark Ortiz", address: "mark@example.com")
        let model = try model(suggest: { _ in [maya, may, mark] })
        model.setEntry(.cc, "maya@example.com,")
        model.focusMoved(to: .to)
        model.setEntry(.to, "ma")
        try await waitForCompose("the suggestions") { !model.suggestions.isEmpty }
        #expect(model.suggestions == [may, mark], "A suggestion repeated an address in Cc")
        model.setEntry(.to, "may@example.com,")
        model.setEntry(.to, "ma")
        try await waitForCompose("the person in neither field", seen: { "It suggests \(model.suggestions)." }) {
            model.suggestions == [mark]
        }
    }
}
