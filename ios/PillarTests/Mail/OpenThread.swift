import MailFeature
import PillarAvatars
import PillarStore
import PillarSync

/// The model of thread `id` of `store`, made as the app makes it: by the mail, for a row of its inbox.
@MainActor
func openThread(
    _ id: String, in store: MailStore, attachments: any AttachmentCaching = FakeAttachmentCache(),
    domainIcons: DomainIcons? = nil
) -> ThreadModel {
    MailModel(
        store: store, syncer: ScriptedSyncer(), attachments: attachments, sender: FakeMailSender(),
        drafts: .temporary(), domainIcons: domainIcons
    ).thread(for: ThreadRoute(threadID: id))
}
