import Foundation
import GRDB
import Observation
import PillarStore
import PillarSync
import os

/// A mail being written, new or a reply or forward (`ReplyRules` fills those in): the From picker (FR-21), the
/// recipients, subject and plain text body, and its send (FR-24) through `MailSender`, into the replied thread for a
/// reply. Every change is kept in the local draft (`DraftStore`) at once, so it survives the
/// app being killed.
///
/// A send needs a connection (decision 0057, Kyle's answer A to PILLAR-D45): with none it is refused, the draft and
/// the sheet stay, and nothing is queued or sent later on its own.
@Observable @MainActor
final class ComposeModel: Identifiable {
    enum Status: Equatable {
        /// Being written, or ready to send.
        case editing
        /// A send is under way; Send is off, so the mail can't go twice.
        case sending
        /// The last send didn't go; the text is kept and Send works again.
        case failed(String)
        /// A send's outcome is unknown, or the app was killed while one was out: Gmail may have the mail, so this draft
        /// is never sent again.
        case unconfirmed
        /// Sent, but Gmail used another From than the one picked (FR-23). The sheet stays to say so.
        case sentFromAnother(String)
        /// Sent, From as picked. The sheet closes.
        case sent
    }

    /// What the From row shows: nothing to send from yet, one address with no menu, or a menu.
    enum FromChoice: Equatable {
        case none
        case single(SendAsAddress)
        case menu([SendAsAddress])
    }

    /// The field the sheet puts the cursor in when it opens.
    enum Field: Hashable {
        case to, cc, bcc, subject, body
    }

    /// The draft's id: the mail's `Message-ID` is made from it.
    let id: UUID
    /// A reply or a forward, or nil for a new mail.
    let kind: Draft.Kind?
    /// A reply's place in its thread, sent with it (`Draft.threading`).
    let threading: Draft.Threading?
    /// The addresses the account may send from (`MailStore.sendableAddresses()`), in Gmail's order. Nothing else can
    /// be picked, and no address can be typed.
    private(set) var addresses: [SendAsAddress] = []
    /// The address picked, from `addresses`.
    var from: String? { didSet { keep() } }
    var to: String { didSet { keep() } }
    var cc: String { didSet { keep() } }
    var bcc: String { didSet { keep() } }
    var subject: String { didSet { keep() } }
    var body: String { didSet { keep() } }
    private(set) var status: Status

    @ObservationIgnored private let sender: any MailSender
    @ObservationIgnored private let drafts: DraftStore
    @ObservationIgnored private var observation: AnyDatabaseCancellable?
    /// A reply or forward as `ReplyRules` filled it in, before any change: it isn't worth keeping or asking about.
    /// Nil for a new mail and a kept draft, and from the first send on: a draft a send was tried with is kept, and
    /// Cancel asks about it, even with nothing changed (PILLAR-D45, A).
    @ObservationIgnored private var untouched: Draft?
    /// Picks the From when the listed addresses no longer hold the one picked, or first arrive: a reply's own rule
    /// (`ReplyRules.from`), so a reply opened before the first send-as listing still goes from the alias it was
    /// sent to (FR-22), else the default address.
    @ObservationIgnored private let pickFrom: ([SendAsAddress]) -> String?
    /// True until `init` is done: the picker's first fill there is no change of Kyle's to keep.
    @ObservationIgnored private var isOpening = true

    /// - Parameters:
    ///   - draft: the kept draft to carry on with, or nil for a new mail.
    ///   - prefilled: with no kept draft, a reply or forward as `ReplyRules` filled it in.
    ///   - pickFrom: for `prefilled`, its From rule; nil for the default address.
    init(
        store: MailStore, sender: any MailSender, drafts: DraftStore, draft: Draft? = nil, prefilled: Draft? = nil,
        pickFrom: (([SendAsAddress]) -> String?)? = nil
    ) {
        let isPrefilled = draft == nil && prefilled != nil
        let draft = draft ?? prefilled ?? Draft(id: UUID())
        id = draft.id
        kind = draft.kind
        threading = draft.threading
        from = draft.from
        to = draft.to
        cc = draft.cc
        bcc = draft.bcc
        subject = draft.subject
        body = draft.body
        status = draft.unconfirmed ? .unconfirmed : .editing
        self.sender = sender
        self.drafts = drafts
        self.pickFrom = pickFrom ?? { addresses in (addresses.first(where: \.isDefault) ?? addresses.first)?.address }
        // Immediate: the picker is filled on the sheet's first frame, and again when a sync replaces the list.
        observation = MailStore.sendableAddressList.start(
            in: store.reader, scheduling: .immediate,
            onError: { error in
                Logger(subsystem: "dev.kylejs.pillar", category: "compose")
                    .error("send-as observation failed: \(String(describing: error), privacy: .public)")
            },
            onChange: { [weak self] addresses in self?.addressesChanged(addresses) })
        // After the picker's first fill, which may have picked a From.
        if isPrefilled { untouched = currentDraft }
        isOpening = false
    }

    /// The sheet's title.
    var title: String {
        switch kind {
        case nil: "New Mail"
        case .reply: "Reply"
        case .replyAll: "Reply All"
        case .forward: "Forward"
        }
    }

    /// Where the cursor starts: a reply's body, at its start above the quote; a forward's To. A new mail opens with
    /// no field chosen.
    var openingField: Field? {
        switch kind {
        case .reply, .replyAll: .body
        case .forward: .to
        case nil: nil
        }
    }

    var fromChoice: FromChoice {
        switch addresses.count {
        case 0: .none
        case 1: .single(addresses[0])
        default: .menu(addresses)
        }
    }

    /// How an address shows in the From row: `Name <address>`, or the address alone.
    static func label(_ address: SendAsAddress) -> String {
        let name = address.displayName.trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? address.address : "\(name) <\(address.address)>"
    }

    /// The entries of a recipient field: split on commas, semicolons and spaces.
    static func entries(_ text: String) -> [String] {
        text.components(separatedBy: CharacterSet(charactersIn: ",;").union(.whitespacesAndNewlines))
            .filter { !$0.isEmpty }
    }

    /// The entries of a recipient field that aren't one plain address, as typed. The field marks them, and Send is
    /// off while any field has one.
    static func invalidEntries(_ text: String) -> [String] {
        entries(text).filter { !OutgoingMail.isValidAddress($0) }
    }

    /// Whether the mail has anything written in it worth keeping: a reply or forward as it opened has not.
    var hasContent: Bool { !currentDraft.isEmpty && currentDraft != untouched }

    var isSending: Bool { status == .sending }

    /// Whether the fields can still change: not while sending, and not once the mail has gone or may have.
    var isEditable: Bool {
        switch status {
        case .editing, .failed: true
        case .sending, .unconfirmed, .sentFromAnother, .sent: false
        }
    }

    var canSend: Bool {
        guard isEditable, pickedAddress != nil else { return false }
        let fields = [to, cc, bcc]
        return fields.contains { !Self.entries($0).isEmpty } && fields.allSatisfy { Self.invalidEntries($0).isEmpty }
    }

    /// What the sheet says under the fields, if anything.
    var statusMessage: String? {
        switch status {
        case .editing, .sending, .sent: nil
        case .failed(let message): message
        case .unconfirmed: Self.message(for: .unconfirmed)
        case .sentFromAnother(let message): message
        }
    }

    /// Sends the mail once. Does nothing unless `canSend`, so a second tap while one send is out sends nothing.
    func send() async {
        guard canSend, let picked = pickedAddress else { return }
        untouched = nil
        status = .sending
        // Kept as unconfirmed before the send goes out: if the app is killed meanwhile, Gmail may have the mail, so
        // the draft a relaunch finds can't be sent again.
        drafts.save(currentDraft)
        let mail = OutgoingMail(
            draftID: id, from: EmailAddress(name: picked.displayName, address: picked.address),
            to: Self.entries(to).map { EmailAddress(address: $0) },
            cc: Self.entries(cc).map { EmailAddress(address: $0) },
            bcc: Self.entries(bcc).map { EmailAddress(address: $0) },
            subject: subject, body: body,
            // A forward's attachments go here once PILLAR-132 carries them.
            inReplyTo: threading?.inReplyTo, references: threading?.references ?? [])
        do {
            let sent = try await sender.send(mail, threadID: threading?.threadID)
            // The mail has gone: nothing is kept that could send it again.
            drafts.delete()
            if case .differs(let sentFrom) = sent.fromCheck {
                status = .sentFromAnother(Self.fromMismatchMessage(picked: picked.address, sentFrom: sentFrom))
            } else {
                status = .sent
            }
        } catch .unconfirmed {
            status = .unconfirmed
            drafts.save(currentDraft)
        } catch {
            // Every other error means Gmail doesn't have the mail, so the kept draft can be sent again.
            status = .failed(Self.message(for: error))
            drafts.save(currentDraft)
        }
    }

    /// Deletes this mail's kept draft, for Cancel's "Discard Draft".
    func discard() {
        drafts.delete(id: id)
    }

    /// What the sheet says when a send fails. Plain words; a refusal from Gmail names its status and reason codes,
    /// never Gmail's message text.
    static func message(for error: SendError) -> String {
        switch error {
        case .noConnection:
            "This mail needs a connection to send, and there's none right now. It's kept here: tap Send again once "
                + "you're online."
        case .needsSignIn:
            "Gmail needs you to sign in again before Pillar can send. The mail is kept here."
        case .refusedAddress:
            "Gmail doesn't let this account send from that address. Pick another From address."
        case .gmailRefused(let status, let reason):
            "Gmail refused to send this mail. (Gmail answered \(status)" + (reason.map { ", \($0)" } ?? "") + ".)"
        case .tooLarge:
            "This mail is over Gmail's 25 MB limit, so it can't be sent."
        case .invalidMail(.noRecipients):
            "Add someone to send this mail to."
        case .invalidMail(.invalidAddress(let field)):
            "An address in \(field) isn't a valid address."
        case .invalidMail:
            "This mail can't be sent as it's written."
        case .unconfirmed:
            "Pillar couldn't tell whether Gmail got this mail, so it may have been sent. Check Sent in Gmail: "
                + "Pillar won't send it again."
        }
    }

    /// What the sheet says when Gmail sent the mail from another address than the one picked (FR-23).
    static func fromMismatchMessage(picked: String, sentFrom: String) -> String {
        "Sent, but Gmail sent it from \(sentFrom), not \(picked)."
    }

    // MARK: Private

    private var pickedAddress: SendAsAddress? {
        addresses.first { $0.address == from }
    }

    private var currentDraft: Draft {
        Draft(id: id, from: from, to: to, cc: cc, bcc: bcc, subject: subject, body: body,
              unconfirmed: status == .sending || status == .unconfirmed, kind: kind, threading: threading)
    }

    private func addressesChanged(_ addresses: [SendAsAddress]) {
        self.addresses = addresses
        // A draft's From stays while the account may still send from it; otherwise the rule picks one.
        if !addresses.contains(where: { $0.address == from }) {
            let picked = pickFrom(addresses)
            // The rule's own pick is no change of Kyle's: a reply still as it opened stays untouched.
            if let opened = untouched, opened == currentDraft { untouched?.from = picked }
            from = picked
        }
    }

    /// Keeps the draft as it now is, while it can still be sent. With nothing worth keeping it deletes only its own
    /// kept draft, never another mail kept beside it.
    private func keep() {
        guard isEditable, !isOpening else { return }
        if hasContent { drafts.save(currentDraft) } else { drafts.delete(id: id) }
    }
}
