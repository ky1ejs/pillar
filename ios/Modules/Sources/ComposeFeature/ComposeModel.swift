import Foundation
import GRDB
import Observation
import PillarContacts
import PillarStore
import PillarSync
import os
import UniformTypeIdentifiers

/// A mail being written, new or a reply or forward (`ReplyRules` fills those in): the From picker (FR-21), the
/// recipients, subject, plain text body and attachments, and its send (FR-24) through `MailSender`, into the replied
/// thread for a reply. Every change is kept in the local draft (`DraftStore`) at once, so it survives the
/// app being killed; an attached file's bytes are kept beside the draft as soon as it is added.
///
/// A forward starts with the original's attachments, as parts of the stored message. Their bytes are fetched
/// through the attachment cache when Send is tapped, each row showing its progress, and kept beside the draft from
/// then on (decision 0067).
@Observable @MainActor
public final class ComposeModel: Identifiable {
    public enum Status: Equatable, Sendable {
        /// Being written, or ready to send.
        case editing
        /// A send is under way; Send is off, so the mail can't go twice.
        case sending
        /// The last send didn't go; the text is kept and Send works again.
        case failed(String)
        /// A send's outcome is unknown, or the app was killed while one was out: Gmail may have the mail, so this draft
        /// is never sent again.
        case unconfirmed
        /// The immutable message is stored for automatic delivery on reconnect.
        case queued
        /// Sent, but Gmail used another From than the one picked (FR-23). The sheet stays to say so.
        case sentFromAnother(String)
        /// Sent, From as picked. The sheet closes.
        case sent
    }

    /// What the From row shows: nothing to send from yet, one address with no menu, or a menu.
    public enum FromChoice: Equatable, Sendable {
        case none
        case single(SendAsAddress)
        case menu([SendAsAddress])
    }

    /// The field the sheet puts the cursor in when it opens.
    public enum Field: Hashable, Sendable {
        case to, cc, bcc, subject, body

        /// The field's name as the sheet says it, such as in "maya@example.com is already in To".
        var title: String {
            switch self {
            case .to: "To"
            case .cc: "Cc"
            case .bcc: "Bcc"
            case .subject: "Subject"
            case .body: "Message"
            }
        }
    }

    /// Where a forward's attachment is while a send fetches it. One with no state has its bytes, or hasn't been
    /// fetched yet.
    public enum AttachmentState: Equatable, Sendable {
        /// Its bytes are being fetched.
        case fetching
        /// Its bytes aren't on the phone and Gmail can't be reached.
        case needsConnection
        /// The fetch failed for another reason, such as Gmail no longer having it, or its file is gone.
        case failed
    }

    /// The draft's id: the mail's `Message-ID` is made from it.
    public let id: UUID
    /// A reply or a forward, or nil for a new mail.
    public let kind: Draft.Kind?
    /// A reply's place in its thread, sent with it (`Draft.threading`).
    let threading: Draft.Threading?
    /// The addresses the account may send from (`MailStore.sendableAddresses()`), in Gmail's order. Nothing else can
    /// be picked, and no address can be typed.
    private(set) var addresses: [SendAsAddress] = []
    /// The address picked, from `addresses`.
    public var from: String? { didSet { keep() } }
    /// The recipient fields as chips, with the entry being typed among them (PILLAR-208). The draft keeps each as
    /// text (`to`, `cc`, `bcc`), as it always has.
    private(set) var toList: RecipientList { didSet { recipientListChanged(.to, from: oldValue) } }
    private(set) var ccList: RecipientList { didSet { recipientListChanged(.cc, from: oldValue) } }
    private(set) var bccList: RecipientList { didSet { recipientListChanged(.bcc, from: oldValue) } }
    /// Each recipient field as the draft keeps it and the send reads it: every chip and the entry, in order, with a
    /// comma and a space between. Setting one reads the text as a field would show it: every entry before the last
    /// separator is a chip, and the text after it, if any, the entry being typed.
    var to: String {
        get { toList.text }
        set { toList = RecipientList(text: newValue) }
    }
    var cc: String {
        get { ccList.text }
        set { ccList = RecipientList(text: newValue) }
    }
    var bcc: String {
        get { bccList.text }
        set { bccList = RecipientList(text: newValue) }
    }
    public var subject: String { didSet { keep() } }
    public var body: String { didSet { keep() } }
    /// The files attached, in the order they were added; a forward's original attachments first.
    public private(set) var attachments: [DraftAttachment] { didSet { keep() } }
    /// The fetch state of each attachment a send is fetching or failed to fetch, by its id.
    public private(set) var attachmentStates: [UUID: AttachmentState] = [:]
    /// The photos picked whose bytes are still loading, in the order picked, one row each. Send is off until every
    /// one is attached or has failed.
    public private(set) var loadingPhotos: [UUID] = []
    public private(set) var status: Status

    @ObservationIgnored private let store: MailStore
    @ObservationIgnored private let sender: any MailSender
    @ObservationIgnored private let drafts: DraftStore
    /// Where a forward's original attachments are fetched from.
    @ObservationIgnored private let cache: any AttachmentCaching
    @ObservationIgnored private var observation: AnyDatabaseCancellable?
    /// A reply, forward or `mailto:` link's mail as it was filled in, before any change: it isn't worth keeping or
    /// asking about. Nil for a blank new mail and a kept draft, and from the first send on: a draft a send was tried
    /// with is kept, and Cancel asks about it, even with nothing changed (PILLAR-D45, A).
    @ObservationIgnored private var untouched: Draft?
    /// Picks the From when the listed addresses no longer hold the one picked, or first arrive: a reply's own rule
    /// (`ReplyRules.from`), so a reply opened before the first send-as listing still goes from the alias it was
    /// sent to (FR-22), else the default address.
    @ObservationIgnored private let pickFrom: ([SendAsAddress]) -> String?
    /// True until `init` is done: the picker's first fill there is no change of Kyle's to keep.
    @ObservationIgnored private var isOpening = true
    /// Set once the sheet is gone, by Discard, a close or sign-out: from then on nothing changes the mail or its
    /// kept draft, so a photo that finishes loading later attaches nothing.
    @ObservationIgnored private(set) var isClosed = false
    /// The photo loads still out, one task per pick, by an id of the pick's own.
    @ObservationIgnored private var photoLoads: [UUID: Task<Void, Never>] = [:]
    /// Finds the people matching a recipient field's current entry: the store's local lookup
    /// (`MailStore.recipientSuggestions(matching:)`) unless a test gives another.
    @ObservationIgnored private let suggest: @Sendable (String) async -> [RecipientSuggestion]
    /// The recipient lookup under way, and a count of the lookups started: a result is shown only while its count is
    /// the latest, so an older keystroke's never replaces a newer one's.
    @ObservationIgnored private var lookup: Task<Void, Never>?
    @ObservationIgnored private var lookupCount = 0
    /// The phone's Contacts, which suggestions also come from once allowed (decision 0105); nil for none.
    @ObservationIgnored private let contacts: (any ContactsProviding)?
    /// The contacts the last Contacts read found for the current field, kept so the rows from stored mail don't
    /// drop them while the next read runs.
    @ObservationIgnored private var contactRows: [RecipientSuggestion] = []

    /// - Parameters:
    ///   - draft: the kept draft to carry on with, or nil for a new mail.
    ///   - prefilled: with no kept draft, a reply or forward as `ReplyRules` filled it in, or a `mailto:` link's mail.
    ///   - pickFrom: for `prefilled`, its From rule; nil for the default address.
    ///   - cache: fetches the bytes of a forward's original attachments.
    ///   - suggest: finds the people matching a recipient entry; nil for the store's lookup.
    ///   - contacts: the phone's Contacts, for suggestions once allowed; nil for none.
    init(
        store: MailStore, sender: any MailSender, drafts: DraftStore, cache: any AttachmentCaching,
        draft: Draft? = nil, prefilled: Draft? = nil, pickFrom: (([SendAsAddress]) -> String?)? = nil,
        suggest: (@Sendable (String) async -> [RecipientSuggestion])? = nil,
        contacts: (any ContactsProviding)? = nil
    ) {
        let isPrefilled = draft == nil && prefilled != nil
        let kept = draft
        let draft = draft ?? prefilled ?? Draft(id: UUID())
        id = draft.id
        kind = draft.kind
        isKeptDraft = kept != nil
        threading = draft.threading
        from = draft.from
        // Every entry a draft holds is a chip, the invalid ones too, but the one still being typed when it was kept
        // (PILLAR-350): as kept one by one (PILLAR-297), or else read from the text, as a draft written before then,
        // a reply and a `mailto:` link's mail are.
        toList = RecipientList(kept: draft.toChips, entryAt: draft.toEntryAt, text: draft.to)
        ccList = RecipientList(kept: draft.ccChips, entryAt: draft.ccEntryAt, text: draft.cc)
        bccList = RecipientList(kept: draft.bccChips, entryAt: draft.bccEntryAt, text: draft.bcc)
        subject = draft.subject
        body = draft.body
        attachments = draft.attachments
        switch try? store.outgoingOutcome(draftID: draft.id) {
        case .delivered, .deliveredFromAnother: status = .sent
        case .refused: status = .editing
        case .queued, .replayRefused: status = .queued
        case .pending: status = .unconfirmed
        case nil: status = draft.unconfirmed ? .unconfirmed : .editing
        }
        self.store = store
        self.sender = sender
        self.drafts = drafts
        self.cache = cache
        self.suggest = suggest ?? { text in (try? await store.recipientSuggestions(matching: text)) ?? [] }
        self.contacts = contacts
        contactsAccess = contacts?.access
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
        lookUpNames()
    }

    /// Whether this opened a kept draft, not a new mail.
    let isKeptDraft: Bool

    /// Where the cursor starts: a reply's body, at its start above the quote; a forward's To, and a new mail's, ready
    /// to be addressed. A kept draft of a new mail opens with no field chosen, as it always has.
    public var openingField: Field? {
        switch kind {
        case .reply, .replyAll: .body
        case .forward: .to
        case nil: isKeptDraft ? nil : .to
        }
    }

    /// What a key or a paste in To does, judged from the text it would put in, before it goes in. A lone line break,
    /// the Return key's, is the Next key: it moves on and puts nothing in, so the text stays as it was, a selection
    /// too. A paste with line breaks, as one address a line brings, goes in with commas between its lines, so the
    /// addresses stay apart. Anything else goes in as it is.
    public enum RecipientInput: Equatable, Sendable {
        case next
        case insert(String)
        case asTyped
    }

    public static func recipientInput(_ replacement: String) -> RecipientInput {
        guard replacement.contains(where: \.isNewline) else { return .asTyped }
        let lines = replacement.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return lines.isEmpty ? .next : .insert(lines.joined(separator: ", "))
    }

    /// The field the Next key moves to from `field`: the next one in the order To, Cc, Bcc, Subject, Message that is in
    /// `showing`. The message is the end of the order, and always the answer when no later field shows.
    static func nextField(after field: Field, showing: Set<Field>) -> Field {
        let order: [Field] = [.to, .cc, .bcc, .subject, .body]
        guard let index = order.firstIndex(of: field) else { return .body }
        return order[(index + 1)...].first { showing.contains($0) } ?? .body
    }

    /// A change of the subject from `old` to `new` that put a line break in, which a subject never has, though it
    /// wraps: the subject to keep, and whether the change was the Return key, which the sheet takes as Next. What
    /// the change put in is `new` less the start and end it shares with `old`. Only a line break is Return over any
    /// selection, which it keeps; text then one line break, which SwiftUI can send as one change, keeps the text and
    /// is Return; a paste's line breaks become single spaces. Nil when `new` has no line break.
    public nonisolated static func subjectInput(old: String, new: String) -> (subject: String, isReturn: Bool)? {
        guard new.contains(where: \.isNewline) else { return nil }
        let start = zip(old, new).prefix { $0 == $1 }.count
        let end = zip(old.dropFirst(start).reversed(), new.dropFirst(start).reversed()).prefix { $0 == $1 }.count
        let inserted = new.dropFirst(start).dropLast(end)
        if let last = inserted.last, last.isNewline, !inserted.dropLast().contains(where: \.isNewline) {
            if inserted.count == 1 { return (old, true) }
            return (new.filter { !$0.isNewline }, true)
        }
        let lines = new.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        return (lines.filter { !$0.isEmpty }.joined(separator: " "), false)
    }

    /// The field Next moves to from `field`, among the rows the sheet shows now.
    func nextField(after field: Field) -> Field {
        Self.nextField(after: field, showing: Set([Field.to, .cc, .bcc, .subject, .body].filter { isShown($0) }))
    }

    /// The Next key in `field`: the field the cursor moves to, which has it here at once (`focusMoved(to:)`), and
    /// whether that field's row was under the suggestion list, so that it is in place for the cursor only on the
    /// next turn. The move ends the lookup of the field left before the sheet's focus follows: a late answer to it,
    /// from Contacts, could otherwise show its list just after Next and take away the row the cursor moves to.
    public func moveToNextField(from field: Field) -> (next: Field, rowComes: Bool) {
        let next = nextField(after: field)
        let rowComes = isUnderSuggestions(next)
        focusMoved(to: next)
        return (next, rowComes)
    }

    public var fromChoice: FromChoice {
        switch addresses.count {
        case 0: .none
        case 1: .single(addresses[0])
        default: .menu(addresses)
        }
    }

    /// What the bar shows for the sending address, and what VoiceOver reads as its value: the picked address, the only
    /// one, or that there is none.
    public var fromText: String {
        switch fromChoice {
        case .none: "No address yet"
        case .single(let address): address.address
        case .menu: from ?? ""
        }
    }

    /// How an address shows in the From menu: `Name <address>`, or the address alone.
    public static func label(_ address: SendAsAddress) -> String {
        let name = address.displayName.trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? address.address : "\(name) <\(address.address)>"
    }

    /// The entries of a recipient field: split on commas, semicolons and spaces.
    nonisolated static func entries(_ text: String) -> [String] {
        text.components(separatedBy: CharacterSet(charactersIn: ",;").union(.whitespacesAndNewlines))
            .filter { !$0.isEmpty }
    }

    /// One entry of a pasted list: the chip's text, and the name given with its address (`Name <address>`), if any.
    struct PastedRecipient: Equatable {
        /// The address; for an entry that isn't one, the entry as pasted.
        let text: String
        let name: String?
    }

    /// The entries of a pasted list, in order. They are separated by commas, semicolons, white space and line breaks,
    /// except inside double quotes and angle brackets. An entry is a plain address, `Name <address>` or
    /// `"Name" <address>`, where the name may hold commas, spaces and other words; the name is kept apart from the
    /// address. An entry that isn't an address, and a `Name <text>` whose text isn't one, is kept as pasted.
    nonisolated static func pastedRecipients(_ text: String) -> [PastedRecipient] {
        let chars = Array(text)
        var found: [PastedRecipient] = []
        // The words since the last entry, each as shown (a quoted one without its quotes) and as pasted.
        var words: [(shown: String, raw: String)] = []
        func flush() {
            found += words.map { PastedRecipient(text: $0.raw, name: nil) }
            words = []
        }
        func isBreak(_ c: Character) -> Bool { c == "," || c == ";" || c.isNewline }
        func next(_ start: Int, _ stop: (Character) -> Bool) -> Int { chars[start...].firstIndex(where: stop) ?? chars.count }
        func wordEnd(_ start: Int) -> Int { next(start + 1) { isBreak($0) || $0.isWhitespace || $0 == "<" } }
        // The `>` closing the `<` at `open`. An address holds no break or bracket, so the search stops at one.
        func closing(_ open: Int) -> Int? {
            let end = next(open + 1) { isBreak($0) || "<>".contains($0) }
            return end < chars.count && chars[end] == ">" ? end : nil
        }
        // The `"` closing the one at `open`, on its line. A bracket ends the search, so an unclosed quote doesn't take
        // in the next entry's address, unless the quotes close and a `<address>` follows them: a name in quotes may
        // hold `<` and `>`, as in `"Chen <work>" <maya@example.com>`.
        func closingQuote(_ open: Int) -> Int? {
            let strict = next(open + 1) { "\"<>".contains($0) || $0.isNewline }
            if strict < chars.count, chars[strict] == "\"" { return strict }
            let close = next(open + 1) { $0 == "\"" || $0.isNewline }
            guard close < chars.count, chars[close] == "\"" else { return nil }
            let after = next(close + 1) { !$0.isWhitespace || $0.isNewline }
            return after < chars.count && chars[after] == "<" && closing(after) != nil ? close : nil
        }
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if isBreak(c) {
                flush()
                i += 1
            } else if c.isWhitespace {
                i += 1
            } else if c == "<", let close = closing(i) {
                let address = String(chars[(i + 1)..<close]).trimmingCharacters(in: .whitespaces)
                let name = words.map(\.shown).joined(separator: " ")
                if OutgoingMail.isValidAddress(address) {
                    found.append(PastedRecipient(text: address, name: name.isEmpty ? nil : name))
                } else {
                    let raw = words.map(\.raw) + [String(chars[i...close])]
                    found.append(PastedRecipient(text: raw.joined(separator: " "), name: nil))
                }
                words = []
                i = close + 1
            } else if c == "\"", let close = closingQuote(i) {
                words.append((String(chars[(i + 1)..<close]), String(chars[i...close])))
                i = close + 1
            } else if c == "<" || c == "\"" {
                // Unclosed: kept as pasted, to the next word (`<`), or to the next break or through a `<address>` (`"`).
                var end = c == "<" ? wordEnd(i) : next(i + 1, isBreak)
                let open = next(i + 1) { "<>".contains($0) || $0.isNewline }
                if c == "\"", open < chars.count, chars[open] == "<", let close = closing(open) { end = close + 1 }
                found.append(PastedRecipient(text: (words.map(\.raw) + [String(chars[i..<end])]).joined(separator: " "), name: nil))
                words = []
                i = end
            } else {
                let word = String(chars[i..<wordEnd(i)])
                words.append((word, word))
                if OutgoingMail.isValidAddress(word) { flush() } // A plain address ends its entry, never part of a name.
                i += word.count
            }
        }
        flush()
        return found
    }

    /// The entries of `field` that aren't one plain address, as typed: its chips in the error style, and the entry
    /// being typed. The field marks them, and Send is off while any field has one.
    func invalidRecipients(_ field: Field) -> [String] {
        list(field).entries.filter { !OutgoingMail.isValidAddress($0) }
    }

    /// The entries `field`'s "Not an address" line names: `invalidRecipients(_:)`, but without the entry being typed
    /// while the suggestions show under the field, as it isn't an address yet. Its chips that aren't keep their warning.
    public func invalidRecipientsShown(_ field: Field) -> [String] {
        guard suggestionsField == field else { return invalidRecipients(field) }
        return list(field).chips.filter { !$0.isAddress }.map(\.text)
    }

    // MARK: Cc and Bcc

    /// Whether the Cc and Bcc rows are open, from the Cc/Bcc control. Not kept in the draft: a draft, reply or forward
    /// always opens with them closed, and the control says what they hold (`copyIndicator`).
    public private(set) var showsCopyFields = false
    /// Whether the Cc/Bcc control's last tap closed the rows, with nothing typed in Cc or Bcc since. Then they stay
    /// closed, a notice in them too: only rows the cursor leaves stay up for their notice (`staysWithoutCursor(_:)`).
    private var closedByControl = false

    /// The field with the cursor, as the sheet last reported it to `focusMoved(to:)`.
    private(set) var focused: Field?

    /// Whether the sheet shows `field`'s row. To and the message always show, and so does the subject, except that a
    /// reply's hides while To is collapsed (`showsSubjectWithoutCursor`). A row with the cursor always shows,
    /// whatever the Cc/Bcc control says, so it never disappears from under the cursor. Otherwise `staysWithoutCursor(_:)`
    /// says.
    public func isShown(_ field: Field) -> Bool {
        field == focused || staysWithoutCursor(field)
    }

    /// Whether `field`'s row shows once the cursor is elsewhere. A reply's subject shows only with To expanded. Cc and Bcc show while they are open, and a field
    /// with an entry that isn't an address shows whatever the control says, so its "Not an address" line is never
    /// hidden. While the fields can't change (`isEditable`), the control can't be tapped either, so a filled Cc or
    /// Bcc shows, read-only, and the reader can see who the mail went to. The Cc/Bcc control moves the cursor out of a
    /// row this is false for as it closes them.
    public func staysWithoutCursor(_ field: Field) -> Bool {
        switch field {
        case .to, .body: true
        case .subject: showsSubjectWithoutCursor
        case .cc:
            showsCopyFields || holdsForNotice(.cc) || !invalidRecipients(.cc).isEmpty
                || (!isEditable && !ccList.entries.isEmpty)
        case .bcc:
            showsCopyFields || holdsForNotice(.bcc) || !invalidRecipients(.bcc).isEmpty
                || (!isEditable && !bccList.entries.isEmpty)
        }
    }

    /// Whether Cc or Bcc stays up for the refused duplicate's notice in it, as when the cursor left it for the subject
    /// or the message. Never once the Cc/Bcc control closed the rows: a close always closes.
    private func holdsForNotice(_ field: Field) -> Bool {
        notice?.field == field && !closedByControl
    }

    // MARK: The To summary and a reply's subject

    /// The names the app knows for addresses, by the address in lower case: from a suggestion picked, or from the
    /// local lookup (`suggest`) once an address is a chip. The chips and the To summary both read them.
    private(set) var names: [String: String] = [:]
    /// The addresses whose name has been looked up, or is being, in lower case, so each is asked once.
    @ObservationIgnored private var namesAsked: Set<String> = []

    /// The name the app knows for `address`, or nil for none.
    func name(for address: String) -> String? {
        names[address.lowercased()]
    }

    /// Whether the sheet has expanded To from its summary, by a tap on it. Kept until the cursor leaves the
    /// recipient fields (`focusMoved(to:)`).
    private(set) var expandsTo = false

    /// The To row's summary while To isn't being edited: the first recipient, by its known name or else its address,
    /// then "+N" for the N others, as "Maya Chen +3". Empty for no recipient.
    public var toSummary: String { Self.summary(of: toList.entries, name: name(for:)) }

    /// The summary of a recipient field's entries, its chips', with `name` giving the name known for an address.
    static func summary(of all: [String], name: (String) -> String?) -> String {
        guard let first = all.first else { return "" }
        let shown = name(first).map { $0.trimmingCharacters(in: .whitespaces) }.flatMap { $0.isEmpty ? nil : $0 } ?? first
        return all.count > 1 ? "\(shown) +\(all.count - 1)" : shown
    }

    /// Every address in To, which VoiceOver reads as the collapsed row's value.
    public var toAddresses: String { toList.entries.joined(separator: ", ") }

    /// Whether To shows as its summary rather than its field: it has a recipient, every entry is an address, and the
    /// cursor is in no recipient field and the reader hasn't tapped the summary. A To with an entry that isn't an
    /// address stays expanded, with its error line, and so does one the mail can no longer change for good. A send
    /// under way (`.sending`) keeps the collapse, so the rows don't jump as it goes out.
    public var toIsCollapsed: Bool {
        guard !mailIsFixed, !expandsTo, !toList.entries.isEmpty, invalidRecipients(.to).isEmpty else { return false }
        return focused != .to && focused != .cc && focused != .bcc
    }

    /// Whether the mail can no longer change for good: closed, or sent or possibly sent. Not while a send is out,
    /// which may still fail and give the fields back.
    private var mailIsFixed: Bool {
        if isClosed { return true }
        return switch status {
        case .unconfirmed, .queued, .sentFromAnother, .sent: true
        case .editing, .failed, .sending: false
        }
    }

    /// The summary's tap: expands To into its field, with every address in full.
    public func expandTo() {
        expandsTo = true
    }

    /// Whether the subject row shows once the cursor is elsewhere. A new mail and a forward always show it. A reply
    /// opens with it collapsed, and it shows with To expanded.
    private var showsSubjectWithoutCursor: Bool {
        switch kind {
        case .reply, .replyAll: !toIsCollapsed
        case .forward, nil: true
        }
    }

    /// What the Cc/Bcc control reads, and VoiceOver with it: "Cc/Bcc" while both are empty, otherwise which of them
    /// hold addresses and how many, such as "Cc 2" or "Cc 1, Bcc 1".
    public var copyIndicator: String {
        let counts = [("Cc", ccList.entries.count), ("Bcc", bccList.entries.count)].filter { $0.1 > 0 }
        return counts.isEmpty ? "Cc/Bcc" : counts.map { "\($0.0) \($0.1)" }.joined(separator: ", ")
    }

    /// The Cc/Bcc control's tap: opens the Cc and Bcc rows, or closes them.
    public func toggleCopyFields() {
        showsCopyFields.toggle()
        closedByControl = !showsCopyFields
    }

    /// The cursor moved to `field`, or out of every field: the Cc and Bcc rows close again once both are empty and
    /// neither has the cursor. The row the cursor leaves hides then if `staysWithoutCursor(_:)` is false for it.
    ///
    /// A recipient field the cursor leaves turns its entry into a chip, and a chip selected in it is no longer. Only
    /// that field: a kept draft's entry in a field the cursor hasn't been in stays the entry (PILLAR-350).
    public func focusMoved(to field: Field?) {
        let left = focused
        focused = field
        if let left, left != field, [Field.to, .cc, .bcc].contains(left), !list(left).entry.isEmpty {
            commitEntry(left)
        }
        if let selected = selectedChip, !list(field ?? .subject).chips.contains(where: { $0.id == selected }) {
            selectedChip = nil
        }
        if field != .to, field != .cc, field != .bcc { expandsTo = false }
        lookUpSuggestions()
        guard showsCopyFields, field != .cc, field != .bcc, ccList.entries.isEmpty, bccList.entries.isEmpty
        else { return }
        showsCopyFields = false
    }

    // MARK: Recipient suggestions

    /// The most suggestions the list shows.
    static let suggestionLimit = 8

    /// The people matching the current entry of the recipient field with the cursor, in the lookup's order, at most
    /// `suggestionLimit`; empty while there is no such entry or no one matches.
    public private(set) var suggestions: [RecipientSuggestion] = []
    /// The field whose row the suggestions show under, or nil while there are none.
    public private(set) var suggestionsField: Field?
    /// Where Contacts access stands, or nil with no Contacts to suggest from.
    private(set) var contactsAccess: ContactsAccess?
    /// Whether the list ends with the "Suggest from Contacts" row: while Contacts access was never asked and the list
    /// shows people from stored mail. Only with them, so an entry no one matches, such as a new address being typed,
    /// never covers the rows below. Compose never asks by itself; only a tap on the row does.
    public private(set) var offersContacts = false

    /// Whether `field`'s row is under the suggestion list, which shows in place of the rows below its field: Cc, Bcc,
    /// the subject, the attachments and the message are hidden under To's list, as the mockup draws it.
    public func isUnderSuggestions(_ field: Field) -> Bool {
        guard let suggestionsField else { return false }
        let order: [Field] = [.to, .cc, .bcc, .subject, .body]
        return order.firstIndex(of: field)! > order.firstIndex(of: suggestionsField)!
    }

    /// A tap on a suggestion: the person becomes a chip, with their name, in place of the entry, and the entry,
    /// empty, stays after it, so the next can be typed in the same field, which keeps the cursor. The list goes.
    public func pick(_ suggestion: RecipientSuggestion) {
        guard isEditable, let field = suggestionsField else { return }
        let name = suggestion.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty { namesAsked.insert(suggestion.address.lowercased()) }
        let refused = updateList(field) { list, placement in
            list.entry = ""
            return list.insertChip(suggestion.address, placement: placement).map { [$0] } ?? []
        }
        if refused.isEmpty, !name.isEmpty { names[suggestion.address.lowercased()] = name }
    }

    // MARK: Chips

    /// The chip selected, by a tap or a Backspace in an empty entry, in whichever field: a Backspace removes it, and
    /// a second tap edits it. Nil for none.
    public private(set) var selectedChip: RecipientChip.ID?

    /// `field`'s chips and entry.
    public func list(_ field: Field) -> RecipientList {
        switch field {
        case .to: toList
        case .cc: ccList
        case .bcc: bccList
        case .subject, .body: RecipientList()
        }
    }

    private func updateList(_ field: Field, _ change: (inout RecipientList) -> Void) {
        updateList(field) { list, _ in
            change(&list)
            return []
        }
    }

    /// Changes `field`'s list, given where every other address in the mail is, and says (`notice`) for each address
    /// the change refused because the mail already had it. The message before it goes: it lasts until the next change.
    @discardableResult
    private func updateList(
        _ field: Field, _ change: (inout RecipientList, RecipientList.Placement) -> [RecipientList.Refusal]
    ) -> [RecipientList.Refusal] {
        guard isEditable else { return [] }
        var elsewhere: [String: Field] = [:]
        for other in [Field.to, .cc, .bcc] where other != field {
            for chip in list(other).chips where chip.isAddress {
                elsewhere[chip.text.lowercased()] = elsewhere[chip.text.lowercased()] ?? other
            }
        }
        let placement = RecipientList.Placement(field: field, elsewhere: elsewhere)
        var refused: [RecipientList.Refusal] = []
        switch field {
        case .to: refused = change(&toList, placement)
        case .cc: refused = change(&ccList, placement)
        case .bcc: refused = change(&bccList, placement)
        case .subject, .body: break
        }
        let next = refused.first.map {
            RecipientNotice(field: field, text: "\($0.address) is already in \($0.field.title)")
        }
        if notice != next { notice = next }
        return refused
    }

    /// The addresses in the mail's chips, lowercased: what a suggestion must not repeat.
    private func addressesInMail() -> Set<String> {
        Set([toList, ccList, bccList].flatMap(\.chips).filter(\.isAddress).map { $0.text.lowercased() })
    }

    /// What the sheet says beside a recipient field it refused an address in, because the mail already has it, and
    /// where: "maya@example.com is already in To". Not an error, so it doesn't turn Send off. It goes with the next
    /// change to any recipient field. A draft that opens holding a duplicate says nothing.
    public struct RecipientNotice: Equatable, Sendable {
        /// The field being edited, which shows the message.
        public let field: Field
        public let text: String
    }

    public private(set) var notice: RecipientNotice?

    /// The last text typed into a recipient field (`setEntry(_:_:pasted:)`), and the list it left, so the same report
    /// again, with nothing changed since, reads as the one it repeats.
    @ObservationIgnored private var lastTyped: (field: Field, text: String, left: RecipientList)?

    /// A tap on "Suggest from Contacts": shows the system prompt, and, once allowed fully or for a limited set,
    /// looks the entry up again with contacts. Denied, the row goes and nothing else changes.
    public func askForContacts() async {
        guard let contacts, contactsAccess == .notAsked else { return }
        let access = await contacts.requestAccess()
        guard !isClosed else { return }
        contactsAccess = access
        lookUpSuggestions()
    }

    /// The rows the list shows: stored mail's people in their order, then contacts no stored row has, by name, then
    /// address, each address once, ignoring case; at most `limit`.
    static func merge(stored: [RecipientSuggestion], contacts: [RecipientSuggestion], limit: Int)
        -> [RecipientSuggestion] {
        var seen = Set<String>()
        var rows: [RecipientSuggestion] = []
        for person in stored where seen.insert(person.address.lowercased()).inserted { rows.append(person) }
        let others = contacts.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.address.lowercased() < $1.address.lowercased() : order == .orderedAscending
        }
        for person in others where seen.insert(person.address.lowercased()).inserted { rows.append(person) }
        return Array(rows.prefix(limit))
    }

    /// The entry of `field` as it is typed: text up to a comma, a semicolon or white space becomes a chip, and the
    /// text after it stays the entry. Typing takes any chip's selection away.
    ///
    /// With `pasted`, the text holds a pasted list, whole: every entry in it becomes a chip, the last too, and a name
    /// given with an address (`Name <address>`) is the chip's name (`pastedRecipients(_:)`). An address the mail
    /// already has, in any field, is refused in either case, and `notice` says where it is.
    public func setEntry(_ field: Field, _ text: String, pasted: Bool = false) {
        guard text != list(field).entry else { return }
        // The field's text binding reports one insert of several entries twice: the text view still holds the whole
        // insert after the first report made chips of it. Read again, it refused its own chips as repeats (PILLAR-297).
        if !pasted, let last = lastTyped, last.field == field, last.text == text, last.left == list(field) { return }
        // Typing in Cc or Bcc after the control closed them is a new edit: its notice holds the row as usual.
        if field == .cc || field == .bcc { closedByControl = false }
        selectedChip = nil
        guard pasted else {
            updateList(field) { list, placement in list.type(text, placement: placement) }
            lastTyped = (field, text, list(field))
            return
        }
        let people = Self.pastedRecipients(text)
        var added: [Bool] = []
        updateList(field) { list, placement in
            list.entry = ""
            let results = people.map { list.insertChip($0.text, placement: placement) }
            added = results.map { $0 == nil }
            return results.compactMap { $0 }
        }
        for (person, wasAdded) in zip(people, added) {
            guard wasAdded, let name = person.name else { continue }
            names[person.text.lowercased()] = name
            namesAsked.insert(person.text.lowercased())
        }
    }

    /// Return, Next, or the cursor leaving: `field`'s entry, if any, becomes a chip, and the entry moves to the end.
    /// An address the mail already has isn't added (`notice`).
    func commitEntry(_ field: Field) {
        updateList(field) { list, placement in list.commit(placement: placement).map { [$0] } ?? [] }
    }

    /// Backspace in `field`'s empty entry: the first selects the chip before the entry, and a second removes it. A
    /// chip already selected in the field is removed.
    public func backspaceInEmptyEntry(_ field: Field) {
        let list = list(field)
        if let selected = selectedChip, list.chips.contains(where: { $0.id == selected }) {
            removeChip(field, selected)
        } else if list.entryIndex > 0 {
            selectedChip = list.chips[list.entryIndex - 1].id
        }
    }

    /// A tap on a chip: the first selects it, and a second turns it back into the entry's text, at its place, so it
    /// can be corrected. An entry being typed becomes a chip first, unless the mail already has it (`notice`).
    public func tapChip(_ field: Field, _ id: RecipientChip.ID) {
        guard isEditable, list(field).chips.contains(where: { $0.id == id }) else { return }
        guard selectedChip == id else {
            selectedChip = id
            return
        }
        selectedChip = nil
        updateList(field) { list, placement in list.edit(id, placement: placement).map { [$0] } ?? [] }
    }

    /// Removes a chip, as VoiceOver's Remove action and a second Backspace do.
    public func removeChip(_ field: Field, _ id: RecipientChip.ID) {
        if selectedChip == id { selectedChip = nil }
        updateList(field) { $0.remove(id) }
    }

    /// What a chip shows: the name the app knows for its address, unless another chip in the sheet with another
    /// address has the same name, when it shows its address; and the address, or the text as typed, otherwise.
    public func chipLabel(_ chip: RecipientChip) -> String {
        guard chip.isAddress, let name = name(for: chip.text) else { return chip.text }
        let all = [toList, ccList, bccList].flatMap(\.chips)
        let shared = all.contains { other in
            other.text.lowercased() != chip.text.lowercased() && self.name(for: other.text) == name
        }
        return shared ? chip.text : name
    }

    /// Looks up the name stored mail gives each chip's address with none known yet, through the same local lookup
    /// the suggestions use, once per address.
    private func lookUpNames() {
        let addresses = [toList, ccList, bccList].flatMap(\.chips).filter(\.isAddress).map { $0.text.lowercased() }
        let suggest = suggest
        for address in addresses where namesAsked.insert(address).inserted {
            Task { [weak self] in
                let found = await suggest(address)
                guard let self, !self.isClosed,
                      let match = found.first(where: { $0.address.lowercased() == address }) else { return }
                let name = match.name.trimmingCharacters(in: .whitespacesAndNewlines)
                if !name.isEmpty, self.names[address] == nil { self.names[address] = name }
            }
        }
    }

    private func recipientListChanged(_ field: Field, from old: RecipientList) {
        keep()
        if old.text != list(field).text || old.entry != list(field).entry { recipientsChanged(field) }
        if old.chips != list(field).chips { lookUpNames() }
    }

    private func recipientsChanged(_ field: Field) {
        guard field == focused else { return }
        lookUpSuggestions()
    }

    /// Looks up the people matching the current entry of the field with the cursor, off the main thread, and shows
    /// them once found, unless a later lookup has started by then. With no entry, no recipient field with the cursor,
    /// or a mail that can't change, the list goes at once. A list under another field goes at once too; one under
    /// this field stays until the new lookup answers, so it doesn't flicker as each letter is typed. The person whose
    /// address the entry already is isn't suggested.
    ///
    /// With Contacts allowed, they are read beside stored mail's lookup, and stored mail's rows show as soon as they
    /// are found, never waiting on Contacts; contacts join them when their read answers. Until then, the contacts
    /// the last read found that still match stay.
    private func lookUpSuggestions() {
        lookupCount += 1
        lookup?.cancel()
        lookup = nil
        let entry = focused.map { list($0).entry } ?? ""
        guard !isClosed, isEditable, let field = focused, [.to, .cc, .bcc].contains(field), !entry.isEmpty else {
            contactRows = []
            showSuggestions([], offering: false, under: nil)
            return
        }
        if suggestionsField != field {
            contactRows = []
            showSuggestions([], offering: false, under: nil)
        }
        let count = lookupCount
        let suggest = suggest
        let contacts = contactsAccess?.canRead == true ? contacts : nil
        let asks = contactsAccess == .notAsked
        // The "Suggest from Contacts" row is one of the list's rows.
        let limit = Self.suggestionLimit - (asks ? 1 : 0)
        let notTheEntry = { (person: RecipientSuggestion) in person.address.lowercased() != entry.lowercased() }
        let kept = contactRows.filter { ContactMatch.matches(entry, name: $0.name, address: $0.address) }
        lookup = Task { [weak self] in
            async let read = contacts?.people(matching: entry)
            let found = await suggest(entry)
            guard let self, !Task.isCancelled, count == self.lookupCount, !self.isClosed else { return }
            // An entry already typed in full is no one to suggest: without this, typing a whole address left the
            // list over the rows below until a separator, and a tap on the subject then missed it.
            // Nor is anyone already in the mail, in any field: read now, since chips may have been made meanwhile.
            let inMail = self.addressesInMail()
            let notInMail = { (person: RecipientSuggestion) in !inMail.contains(person.address.lowercased()) }
            let stored = found.filter(notTheEntry).filter(notInMail)
            let offers = asks && !stored.isEmpty
            let kept = kept.filter(notInMail)
            self.contactRows = kept
            self.showSuggestions(Self.merge(stored: stored, contacts: kept, limit: limit), offering: offers,
                                 under: field)
            guard let people = await read else { return }
            guard !Task.isCancelled, count == self.lookupCount, !self.isClosed else { return }
            let nowInMail = self.addressesInMail()
            self.contactRows = people.filter(notTheEntry).filter { !nowInMail.contains($0.address.lowercased()) }
            self.showSuggestions(Self.merge(stored: stored, contacts: self.contactRows, limit: limit),
                                 offering: offers, under: field)
        }
    }

    private func showSuggestions(_ found: [RecipientSuggestion], offering: Bool, under field: Field?) {
        let field = found.isEmpty && !offering ? nil : field
        let offering = field != nil && offering
        if suggestions != found { suggestions = found }
        if offersContacts != offering { offersContacts = offering }
        if suggestionsField != field { suggestionsField = field }
    }

    /// Whether the mail has anything written in it worth keeping: a reply or forward as it opened has not.
    var hasContent: Bool { !currentDraft.isEmpty && currentDraft != untouched }

    /// Whether Cancel asks before closing: a photo still loading counts, so it is never dropped without a word.
    public var asksBeforeClosing: Bool { hasContent || !loadingPhotos.isEmpty }

    /// What the keep-or-discard dialog says while a photo loads, as Keep Draft stops the load.
    public var keepDraftNote: String? { loadingPhotos.isEmpty ? nil : "A photo is still loading and won't be kept." }

    public var isSentFromAnother: Bool {
        if case .sentFromAnother = status { return true }
        return false
    }

    public var isSending: Bool { status == .sending }

    /// Whether the sheet can close for a `mailto:` link with nothing lost: what is written is already the kept
    /// draft, or queued. Not during a send or a photo's load, nor while the sheet says which address a sent mail went
    /// from.
    public var canStepAside: Bool {
        switch status {
        case .editing, .failed, .unconfirmed, .queued: loadingPhotos.isEmpty
        case .sending, .sentFromAnother, .sent: false
        }
    }

    /// Whether the fields can still change: not while sending, and not once the mail has gone or may have.
    public var isEditable: Bool {
        guard !isClosed else { return false }
        return switch status {
        case .editing, .failed: true
        case .sending, .unconfirmed, .queued, .sentFromAnother, .sent: false
        }
    }

    public var canSend: Bool {
        guard isEditable, pickedAddress != nil, loadingPhotos.isEmpty else { return false }
        let fields: [Field] = [.to, .cc, .bcc]
        return fields.contains { !list($0).entries.isEmpty } && fields.allSatisfy { invalidRecipients($0).isEmpty }
    }

    /// What the sheet says under the fields, if anything.
    public var statusMessage: String? {
        switch status {
        case .editing, .sending, .sent: nil
        case .failed(let message): message
        case .unconfirmed: Self.message(for: .unconfirmed)
        case .queued: "Mail queued. Pillar will send it when Gmail is reachable."
        case .sentFromAnother(let message): message
        }
    }

    // MARK: Attachments

    /// Attaches the file at `url`, such as one the file importer picked, by copying it beside the draft. A file
    /// from outside the app's container is read under its security scope. Returns false, attaching nothing, when it
    /// can't be read or the mail can't change.
    @discardableResult
    public func attachFile(at url: URL) -> Bool {
        guard isEditable else { return false }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let attachmentID = UUID()
        do {
            let size = try drafts.copyFile(at: url, as: attachmentID, draft: id)
            let filename = url.lastPathComponent
            attachments.append(DraftAttachment(
                id: attachmentID, filename: filename, mimeType: Self.mimeType(forFilename: filename), size: size,
                source: .file))
            return true
        } catch {
            drafts.removeFile(of: attachmentID, draft: id)
            Logger(subsystem: "dev.kylejs.pillar", category: "compose")
                .error("couldn't attach a file: \(String(describing: error), privacy: .public)")
            attachFailed()
            return false
        }
    }

    /// Attaches `data`, such as a photo the photo picker loaded, as `filename` of type `mimeType`, kept beside the
    /// draft. Returns false, attaching nothing, when it can't be kept or the mail can't change.
    @discardableResult
    func attach(_ data: Data, filename: String, mimeType: String) -> Bool {
        guard isEditable else { return false }
        let attachmentID = UUID()
        do {
            try drafts.keepFile(data, as: attachmentID, draft: id)
        } catch {
            Logger(subsystem: "dev.kylejs.pillar", category: "compose")
                .error("couldn't keep an attachment: \(String(describing: error), privacy: .public)")
            attachFailed()
            return false
        }
        attachments.append(DraftAttachment(
            id: attachmentID, filename: filename, mimeType: mimeType, size: data.count, source: .file))
        return true
    }

    /// A photo the photo picker returned: its type, and a load of its bytes, which can take seconds (a HEIC photo is
    /// converted, and one kept in iCloud is downloaded first). Nil from `load` means it couldn't be loaded.
    public struct PickedPhoto: Sendable {
        let type: UTType
        let load: @Sendable () async -> Data?

        public init(type: UTType, load: @escaping @Sendable () async -> Data?) {
            self.type = type
            self.load = load
        }
    }

    /// Attaches the photos the photo picker returned, in order, each as its own row that shows it loading until its
    /// bytes are kept beside the draft. Send is off while any is loading. A close or Discard stops the loads, and a
    /// load that ends after one attaches nothing.
    @discardableResult
    public func attachPhotos(_ photos: [PickedPhoto]) -> Task<Void, Never>? {
        guard isEditable, !photos.isEmpty else { return nil }
        let ids = photos.map { _ in UUID() }
        loadingPhotos += ids
        let pick = UUID()
        let task = Task {
            for (photoID, photo) in zip(ids, photos) {
                let data = await photo.load()
                // Closed meanwhile: `close()` has cleared the rows, and nothing may change the draft now.
                guard !Task.isCancelled, !isClosed else { return }
                loadingPhotos.removeAll { $0 == photoID }
                if let data {
                    let name = Self.photoFilename(type: photo.type, taken: attachments.map(\.filename))
                    attach(data, filename: name, mimeType: photo.type.preferredMIMEType ?? "image/jpeg")
                } else {
                    attachFailed()
                }
            }
            photoLoads[pick] = nil
        }
        photoLoads[pick] = task
        return task
    }

    /// Says that a picked file or photo couldn't be read, so nothing was attached.
    func attachFailed() {
        guard isEditable else { return }
        status = .failed(Self.attachFailedMessage)
    }

    /// Removes an attachment, and the bytes kept for it. A forward sends without it.
    public func removeAttachment(_ attachmentID: UUID) {
        guard isEditable, let index = attachments.firstIndex(where: { $0.id == attachmentID }) else { return }
        let removed = attachments.remove(at: index)
        let couldNotFetch = attachmentStates.removeValue(forKey: attachmentID) != nil
        if removed.source == .file { drafts.removeFile(of: attachmentID, draft: id) }
        // The send's message was about the attachments that couldn't be fetched: with the last of them gone, so is it.
        if couldNotFetch, attachmentStates.isEmpty, case .failed = status {
            status = .editing
        }
    }

    #if DEBUG
    /// Debug builds only, for UI tests and captures in the fake-data mode, which can't drive the system pickers:
    /// attaches the next of two made-up files, a text file with a non-ASCII name and a PNG, in turn.
    public func attachTestFile() {
        let fixtures: [(name: String, type: String, data: Data)] = [
            ("Café notes.txt", "text/plain", Data("Made-up notes for the spring fair.\nStalls open at ten.\n".utf8)),
            ("Hall plan.png", "image/png", FakeGmailServer.logo),
        ]
        let fixture = fixtures[attachments.count % fixtures.count]
        attach(fixture.data, filename: fixture.name, mimeType: fixture.type)
    }
    #endif

    /// What a photo's row says while its bytes load.
    public static let loadingPhotoDetail = "Loading…"

    /// What the sheet says when a picked file or photo couldn't be read or kept. Nothing was attached.
    static let attachFailedMessage = "That file couldn't be attached. Try picking it again."

    /// What an attachment's row says under its name: its size, or how its fetch is going.
    public func detail(of attachment: DraftAttachment) -> String {
        let size = ByteCountFormatter.string(fromByteCount: Int64(attachment.size), countStyle: .file)
        return switch attachmentStates[attachment.id] {
        case nil: size
        case .fetching: "\(size), downloading…"
        case .needsConnection: "Needs a connection to download"
        case .failed: "Couldn't be downloaded"
        }
    }

    /// What VoiceOver reads for an attachment's preview: its name, its size, and how its fetch is going, if it is.
    public func accessibilityLabel(of attachment: DraftAttachment) -> String {
        let size = ByteCountFormatter.string(fromByteCount: Int64(attachment.size), countStyle: .file)
        let state: String? = switch attachmentStates[attachment.id] {
        case nil: nil
        case .fetching: "downloading"
        case .needsConnection: "needs a connection to download"
        case .failed: "couldn't be downloaded"
        }
        return ([attachment.filename, size] + (state.map { [$0] } ?? [])).joined(separator: ", ")
    }

    /// What VoiceOver reads for a photo's preview while its bytes load.
    public static let loadingPhotoLabel = "Photo, loading"

    /// The file an attachment's preview makes its thumbnail from: the bytes kept beside the draft, for an image only.
    /// Nil for any other file, and for a forward's original, whose bytes aren't fetched until Send: the preview never
    /// reads more than the kept file, and never fetches anything for a thumbnail.
    public func thumbnailFile(of attachment: DraftAttachment) -> URL? {
        guard attachment.source == .file, UTType(mimeType: attachment.mimeType)?.conforms(to: .image) == true else {
            return nil
        }
        return drafts.fileURL(of: attachment.id, draft: id)
    }

    /// Whether a file or photo can be attached: only while the mail can still change, as for every other field.
    public var canAttach: Bool { isEditable }

    /// The name a photo from the photo picker is attached as: `Photo.<extension>` for its type, numbered after the
    /// first so no two attachments share a name.
    static func photoFilename(type: UTType, taken: [String]) -> String {
        let pathExtension = type.preferredFilenameExtension ?? "jpg"
        var number = 1
        while true {
            let name = number == 1 ? "Photo.\(pathExtension)" : "Photo \(number).\(pathExtension)"
            if !taken.contains(name) { return name }
            number += 1
        }
    }

    /// The MIME type a file is sent as, from its name's extension: `application/octet-stream` when the extension
    /// names no known type.
    static func mimeType(forFilename filename: String) -> String {
        let pathExtension = (filename as NSString).pathExtension
        guard !pathExtension.isEmpty, let type = UTType(filenameExtension: pathExtension) else {
            return "application/octet-stream"
        }
        return type.preferredMIMEType ?? "application/octet-stream"
    }

    /// Sends the mail once. Does nothing unless `canSend`, so a second tap while one send is out sends nothing.
    ///
    /// Before any request it refuses a mail certainly over Gmail's limit (`OutgoingMail.maxMessageBytes`). It then
    /// fetches a forward's attachments not yet fetched, and refuses, sending nothing, when one can't be.
    public func send() async {
        guard canSend, let picked = pickedAddress else { return }
        // An entry still being typed counts among the fields' addresses, so it is committed first: an address the
        // mail already has is dropped then (`notice`), as when the cursor leaves the field. That can't change
        // `canSend`: the entry was already counted, and the address it duplicates stays in the mail.
        for field in [Field.to, .cc, .bcc] where !list(field).entry.isEmpty { commitEntry(field) }
        untouched = nil
        let minimum = OutgoingMail.minimumEncodedSize(attachmentSizes: attachments.map(\.size), text: body)
        guard minimum <= OutgoingMail.maxMessageBytes else {
            status = .failed(Self.message(for: .tooLarge))
            drafts.save(currentDraft)
            return
        }
        status = .sending
        let files: [OutgoingAttachment]
        do {
            files = try await attachmentFiles()
        } catch {
            guard !isClosed else { return }
            // Nothing has been sent, so the draft isn't marked unconfirmed.
            status = .failed(Self.message(for: error))
            drafts.save(currentDraft)
            return
        }
        guard !isClosed else { return }
        // Kept as unconfirmed before the send goes out: if the app is killed meanwhile, Gmail may have the mail, so
        // the draft a relaunch finds can't be sent again.
        drafts.save(currentDraft)
        let mail = OutgoingMail(
            draftID: id, from: EmailAddress(name: picked.displayName, address: picked.address),
            to: toList.entries.map { EmailAddress(address: $0) },
            cc: ccList.entries.map { EmailAddress(address: $0) },
            bcc: bccList.entries.map { EmailAddress(address: $0) },
            subject: subject, body: body, attachments: files,
            inReplyTo: threading?.inReplyTo, references: threading?.references ?? [])
        do {
            let result = try await sender.send(mail, threadID: threading?.threadID)
            guard !isClosed else { return }
            drafts.delete(id: id)
            drafts.recoverOutgoingSends(in: store)
            switch result {
            case .queued:
                status = .queued
            case .sent(let sent):
                if case .differs(let sentFrom) = sent.fromCheck {
                    status = .sentFromAnother(Self.fromMismatchMessage(picked: picked.address, sentFrom: sentFrom))
                } else {
                    status = .sent
                }
            }
        } catch .unconfirmed {
            guard !isClosed else { return }
            status = .unconfirmed
            drafts.save(currentDraft)
        } catch {
            guard !isClosed else { return }
            // Every other error means Gmail doesn't have the mail, so the kept draft can be sent again.
            status = .failed(Self.message(for: error))
            drafts.save(currentDraft)
        }
    }

    /// Deletes this mail's kept draft, for Cancel's "Discard Draft", and closes the mail.
    public func discard() throws {
        try drafts.discard(id: id, in: store)
        close()
    }

    /// Closes the mail as its sheet goes, or at sign-out: stops the photo loads still out, and from then on nothing
    /// changes the mail or its kept draft. A draft already kept stays as it is.
    public func close() {
        isClosed = true
        lookup?.cancel()
        lookup = nil
        for load in photoLoads.values { load.cancel() }
        photoLoads = [:]
        loadingPhotos = []
    }

    /// What the sheet says when a send fails. Plain words; a refusal from Gmail names its status and reason codes,
    /// never Gmail's message text.
    static func message(for error: SendError) -> String {
        switch error {
        case .noConnection:
            "This mail needs a connection to send, and there's none right now. It's kept here: tap Send again once "
                + "you're online."
        case .localStorage:
            "Pillar couldn't save this mail for sending. It's kept here. Try Send again."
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

    /// Why a send's attachments couldn't all be fetched or read. Names no attachment: its row says which.
    enum AttachmentFetchError: Error, Equatable {
        /// One isn't on the phone and Gmail can't be reached.
        case needsConnection
        /// One couldn't be fetched or read for another reason.
        case failed
    }

    /// What the sheet says when a send's attachments couldn't all be fetched or read. Nothing was sent.
    static func message(for error: AttachmentFetchError) -> String {
        switch error {
        case .needsConnection:
            "An attachment isn't on this iPhone yet, and there's no connection to download it, so nothing was sent. "
                + "Tap Send again once you're online, or remove it to send without it."
        case .failed:
            "An attachment couldn't be downloaded from Gmail, so nothing was sent. Remove it to send without it."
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
              unconfirmed: status == .sending || status == .unconfirmed, kind: kind, threading: threading,
              attachments: attachments, toChips: toList.entries, ccChips: ccList.entries, bccChips: bccList.entries,
              toEntryAt: toList.keptEntryAt, ccEntryAt: ccList.keptEntryAt, bccEntryAt: bccList.keptEntryAt)
    }

    /// The bytes of every attachment, in order, for the send. A forward's original attachment is fetched through
    /// the cache, one at a time with its row showing it, and kept beside the draft from then on, so a send that
    /// fails later doesn't need it fetched again. Every fetch is tried, so each row says how it went.
    private func attachmentFiles() async throws(AttachmentFetchError) -> [OutgoingAttachment] {
        var failure: AttachmentFetchError?
        for attachment in attachments {
            guard case .original(let messageID, let partID) = attachment.source else { continue }
            attachmentStates[attachment.id] = .fetching
            do {
                let data = try await cache.contents(messageID: messageID, partID: partID)
                guard !isClosed else { return [] }
                try drafts.keepFile(data, as: attachment.id, draft: id)
                if let index = attachments.firstIndex(where: { $0.id == attachment.id }) {
                    attachments[index].source = .file
                    attachments[index].size = data.count
                }
                attachmentStates[attachment.id] = nil
            } catch is URLError, AccessTokenError.refreshUnavailable {
                guard !isClosed else { return [] }
                // As the thread's attachment list reads it (`AttachmentOpener`): Gmail can't be reached.
                attachmentStates[attachment.id] = .needsConnection
                failure = failure ?? .needsConnection
            } catch {
                guard !isClosed else { return [] }
                attachmentStates[attachment.id] = .failed
                failure = .failed
            }
        }
        if let failure { throw failure }
        var files: [OutgoingAttachment] = []
        for attachment in attachments {
            guard let data = try? drafts.fileData(of: attachment.id, draft: id) else {
                attachmentStates[attachment.id] = .failed
                throw .failed
            }
            files.append(OutgoingAttachment(filename: attachment.filename, mimeType: attachment.mimeType, data: data))
        }
        return files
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
        if hasContent {
            drafts.save(currentDraft)
        } else {
            drafts.delete(id: id)
            drafts.recoverOutgoingSends(in: store)
        }
    }
}

/// One recipient in a field: an address, or text that isn't one, kept as typed so it can be corrected.
public struct RecipientChip: Identifiable, Equatable, Sendable {
    public let id: UUID
    /// The address, or the text as typed.
    public let text: String

    init(_ text: String) {
        id = UUID()
        self.text = text
    }

    /// Whether the text is one plain address; a chip that isn't shows in the error style and keeps Send off.
    public var isAddress: Bool { OutgoingMail.isValidAddress(text) }
}

/// A recipient field's chips, and the entry being typed among them: at the end, or at a chip's place while that chip
/// is edited. Its `text` is what the draft keeps.
public struct RecipientList: Equatable, Sendable {
    public private(set) var chips: [RecipientChip] = []
    /// The text being typed, with no separator in it.
    public internal(set) var entry = ""
    /// Where the entry sits among the chips: the count of chips before it.
    public private(set) var entryIndex = 0

    init() {}

    /// The field as `text` reads: every entry before its last separator a chip, and the text after it the entry.
    init(text: String) {
        type(text)
    }

    /// A draft's field, every entry a chip, the invalid ones too, with no duplicate check: `kept`, the chips as the
    /// draft kept them one by one, when they are `text` split, and otherwise `text` read as the field would show it.
    /// With `kept`, the one at `entryAt` is the entry again, at its place, so committing it runs the duplicate check.
    init(kept: [String]?, entryAt: Int? = nil, text: String) {
        if let kept, kept.joined(separator: ", ") == text {
            var place: Int?
            for (index, chip) in kept.enumerated() where !chip.isEmpty {
                if index == entryAt {
                    entry = chip
                    place = chips.count
                } else {
                    insertChip(chip)
                }
            }
            entryIndex = place ?? chips.count
        } else {
            type(text)
            commit()
        }
    }

    /// Every chip's text, with the entry at its place if it has any: what the mail is sent to.
    var entries: [String] {
        var all = chips.map(\.text)
        if !entry.isEmpty { all.insert(entry, at: entryIndex) }
        return all
    }

    /// The field as the draft keeps it: its entries with a comma and a space between.
    var text: String { entries.joined(separator: ", ") }

    /// Where the entry is in `entries`, as the draft keeps it, or nil when it has no text.
    var keptEntryAt: Int? { entry.isEmpty ? nil : entryIndex }

    /// Where the mail's addresses are, for a change that must not add one twice: the field this list is, and the
    /// fields' other chips by address, lowercased.
    struct Placement {
        let field: ComposeModel.Field
        let elsewhere: [String: ComposeModel.Field]
    }

    /// An address a change left out because the mail already has it, in `field`.
    struct Refusal: Equatable {
        let address: String
        let field: ComposeModel.Field
    }

    /// Makes the entry, if any, a chip at its place, and leaves the entry, empty, at the end. With `placement`, an
    /// address the mail already has isn't added, and is returned.
    @discardableResult
    mutating func commit(placement: Placement? = nil) -> Refusal? {
        var refusal: Refusal?
        if !entry.isEmpty {
            let text = entry
            entry = ""
            refusal = insertChip(text, placement: placement)
        }
        entryIndex = chips.count
        return refusal
    }

    /// Takes `text` as the entry's new text: each entry in it before its last separator becomes a chip, in order,
    /// and what follows the last separator stays the entry.
    /// With `placement`, an address the mail already has isn't added, and is returned.
    @discardableResult
    mutating func type(_ text: String, placement: Placement? = nil) -> [Refusal] {
        let separators = CharacterSet(charactersIn: ",;").union(.whitespacesAndNewlines)
        let scalars = text.unicodeScalars
        guard let last = scalars.lastIndex(where: separators.contains) else {
            entry = text
            return []
        }
        let refused = ComposeModel.entries(String(scalars[..<last])).compactMap { insertChip($0, placement: placement) }
        entry = String(scalars[scalars.index(after: last)...])
        return refused
    }

    /// Puts a chip of `text` at the entry's place, before the entry, unless `text` is an address the mail already
    /// has, ignoring case, in this list or in another (`placement`): then nothing is added, and the refusal says where
    /// it is. Text that isn't an address is always added, as typed.
    @discardableResult
    mutating func insertChip(_ text: String, placement: Placement? = nil) -> Refusal? {
        if let placement, OutgoingMail.isValidAddress(text) {
            let key = text.lowercased()
            if chips.contains(where: { $0.isAddress && $0.text.lowercased() == key }) {
                return Refusal(address: text, field: placement.field)
            }
            if let field = placement.elsewhere[key] { return Refusal(address: text, field: field) }
        }
        chips.insert(RecipientChip(text), at: entryIndex)
        entryIndex += 1
        return nil
    }

    /// Turns chip `id` back into the entry's text, at its place. An entry being typed becomes a chip first, but
    /// an address the mail already has (`placement`) isn't added, and is returned.
    mutating func edit(_ id: RecipientChip.ID, placement: Placement) -> Refusal? {
        let refusal = entry.isEmpty ? nil : insertChip(entry, placement: placement)
        guard let index = chips.firstIndex(where: { $0.id == id }) else { return refusal }
        entry = chips.remove(at: index).text
        entryIndex = index
        return refusal
    }

    mutating func remove(_ id: RecipientChip.ID) {
        guard let index = chips.firstIndex(where: { $0.id == id }) else { return }
        chips.remove(at: index)
        if index < entryIndex { entryIndex -= 1 }
    }
}
