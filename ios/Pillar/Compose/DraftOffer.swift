import PillarStore

/// The "Carry on with your unsent mail?" dialog's question, asked when New Mail, Reply, Reply All or Forward finds a
/// draft kept (decision 0062). A reply waits here as its inputs only: no compose sheet is built for it, so nothing
/// watches the send-as list or writes to the draft store until Kyle picks Discard Draft.
@MainActor
struct DraftOffer {
    /// The reply or forward Discard Draft opens; nil for New Mail.
    let reply: (kind: Draft.Kind, item: ThreadMessage)?

    /// Continue Draft: the kept draft.
    func continueDraft(in mail: MailModel) -> ComposeModel {
        mail.compose(mail.drafts.load())
    }

    /// Discard Draft: deletes the kept draft, then opens the reply, or a new mail.
    func discardDraft(in mail: MailModel) -> ComposeModel {
        mail.drafts.delete()
        guard let reply else { return mail.compose(nil) }
        return mail.reply(reply.kind, to: reply.item)
    }
}
