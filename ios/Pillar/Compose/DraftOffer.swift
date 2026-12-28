import PillarStore
import PillarSync

/// The kept-draft dialog's question, asked when New Mail, Reply, Reply All, Forward or a `mailto:` link finds a
/// draft kept (decision 0062). A reply waits here as its inputs only: no compose sheet is built for it, so nothing
/// watches the send-as list or writes to the draft store until Kyle picks Discard Draft.
@MainActor
struct DraftOffer {
    /// The reply or forward Discard Draft opens; nil for New Mail and a link.
    let reply: (kind: Draft.Kind, item: ThreadMessage)?
    /// The `mailto:` link Discard Draft opens; nil for the others.
    var mailto: MailtoLink?

    /// An unknown send outcome must not be described as unsent mail.
    static func title(unconfirmed: Bool) -> String {
        unconfirmed ? "This mail may have been sent. Continue draft?" : "Carry on with your unsent mail?"
    }

    /// Continue Draft: the kept draft.
    func continueDraft(with opener: ComposeOpener) -> ComposeModel {
        opener.compose(opener.drafts.load(in: opener.store))
    }

    /// Discard Draft: deletes the kept draft, then opens the reply, the link's mail, or a new mail.
    func discardDraft(with opener: ComposeOpener) throws -> ComposeModel {
        if let id = opener.drafts.load(in: opener.store)?.id { try opener.drafts.discard(id: id, in: opener.store) }
        if let mailto { return opener.compose(mailto) }
        guard let reply else { return opener.compose(nil) }
        return opener.reply(reply.kind, to: reply.item)
    }
}
