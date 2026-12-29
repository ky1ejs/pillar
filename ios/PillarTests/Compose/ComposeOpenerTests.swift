import ComposeFeature
import Foundation
import MailFeature
import PillarAuth
import PillarService
import PillarStore
import PillarSync
import SwiftUI
import Testing
import UIKit
@testable import Pillar

/// Compose and the mail it belongs to: what the mail ends in compose, through the hooks `ComposeOpener` installs.
@MainActor
struct ComposeOpenerTests {
    /// Says when the mail stops it, which sign-out does before it erases anything.
    @MainActor
    private final class StoppedSyncer: MailSyncing {
        var onCancel: (() -> Void)?

        func sync() async throws -> SyncEngine.Outcome { .full }
        func cancelSync() async {}
        func cancel() async { onCancel?() }
    }

    private func link() throws -> MailtoLink {
        let url = try #require(URL(string: "mailto:ada@example.com?subject=Hello"))
        return try #require(MailtoLink(url))
    }

    private func signedOutAuth(onSignOut: @escaping SignOutHook) -> AuthModel {
        AuthModel(
            setup: .configured(google: FakeGoogleSignInClient(), service: FakeMailServiceClient()),
            secrets: InMemorySecretStore(), onSignOut: onSignOut)
    }

    /// The order at sign-out: compose is closed and the waiting link gone while the store and the draft are still
    /// whole, so nothing the sheet still does can write to an emptied mailbox.
    @Test func signOutEndsComposeBeforeItErasesTheMail() async throws {
        let store = try ComposeFixture.store()
        try store.apply(SyncBatch(messages: [], historyID: "100"))
        let syncer = StoppedSyncer()
        let mail = MailModel(store: store, syncer: syncer)
        let opener = ComposeOpener(mail: mail)
        let auth = signedOutAuth { try await mail.eraseAll() }
        await auth.start()
        await auth.signIn()
        try #require(auth.isSignedIn)
        let compose = opener.compose(nil)
        compose.to = "bruno@example.com"
        opener.open(try link())
        var stops = 0
        syncer.onCancel = {
            stops += 1
            #expect(!compose.isEditable, "The sheet was open as the erase began")
            #expect(opener.pendingMailto == nil, "The link waited on as the erase began")
            #expect(mail.drafts.load()?.id == compose.id, "The draft went before the sheet closed")
            #expect((try? store.historyID()) != nil, "The store was erased before the sheet closed")
        }

        await auth.signOut()
        await auth.waitForSignOutHook()

        #expect(stops == 1)
        #expect(mail.drafts.load() == nil)
        #expect(try store.historyID() == nil)
        // The closed sheet keeps nothing for the next account.
        compose.to = "cleo@example.com"
        #expect(mail.drafts.load() == nil)
    }

    /// A UI test's scenario switch forgets the waiting link, and leaves the open sheet's model as it is.
    @Test(arguments: [false, true])
    func startingOverForgetsAWaitingLinkOnly(keepingStore: Bool) async throws {
        let mail = MailModel(store: try MailStore.inMemory(), syncer: ScriptedSyncer())
        let opener = ComposeOpener(mail: mail)
        let compose = opener.compose(nil)
        opener.open(try link())
        await mail.startOver(keepingStore: keepingStore)
        #expect(opener.pendingMailto == nil)
        #expect(compose.isEditable)
    }

    /// A link that arrives on the sign-in screen waits there, and opens once, filled in, after the sign-in.
    @Test(.timeLimit(.minutes(1)))
    func aLinkThatArrivesSignedOutOpensOnceSignedIn() async throws {
        let mail = MailModel(store: try MailStore.inMemory(), syncer: ScriptedSyncer())
        let opener = ComposeOpener(mail: mail)
        let auth = signedOutAuth {}
        await auth.start()
        let host = try ImageHost()
        defer { host.close() }
        host.window.rootViewController = UIHostingController(
            rootView: RootView(auth: auth, mail: mail, composeOpener: opener).installsMailRedaction())
        opener.open(try link())
        try await Task.sleep(for: .milliseconds(300))
        #expect(opener.pendingMailto != nil, "The sign-in screen took the link")
        #expect(host.window.rootViewController?.presentedViewController == nil)

        await auth.signIn()
        while host.window.rootViewController?.presentedViewController == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(opener.pendingMailto == nil, "The link would open again")
        #expect(mail.drafts.load() == nil, "A link's mail was kept before it was changed")
        let sheet = try #require(host.window.rootViewController?.presentedViewController)
        sheet.dismiss(animated: false)
        while host.window.rootViewController?.presentedViewController === sheet {
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(300))
        #expect(host.window.rootViewController?.presentedViewController == nil, "The link opened twice")
    }

    /// The mail holds the opener through its hooks, and the opener holds nothing back: neither keeps the other.
    @Test func theHooksHoldTheOpenerAsLongAsTheMailAndNoLonger() async throws {
        var mail: MailModel? = MailModel(store: try MailStore.inMemory(), syncer: ScriptedSyncer())
        var opener: ComposeOpener? = ComposeOpener(mail: try #require(mail))
        weak let heldMail = mail
        weak let heldOpener = opener
        opener = nil
        #expect(heldOpener != nil, "The opener went while its mail was there, so sign-out would close nothing")
        mail = nil
        #expect(heldMail == nil, "The hooks keep the mail")
        #expect(heldOpener == nil, "The hooks keep the opener")
    }

    /// Sign-out deletes the draft with the rest of the account's mail.
    @Test func signOutDeletesTheDraft() async throws {
        let drafts = DraftStore.temporary()
        let mail = MailModel(
            store: try ComposeFixture.store(), syncer: ScriptedSyncer(), attachments: FakeAttachmentCache(),
            sender: FakeMailSender(), drafts: drafts)
        ComposeOpener(mail: mail).compose(nil).to = "ada@example.com"
        #expect(drafts.load() != nil)
        try await mail.eraseAll()
        #expect(drafts.load() == nil)
    }

    /// Sign-out closes the open compose model: a photo still loading then attaches nothing and keeps no draft.
    @Test func signOutStopsAPhotoStillLoading() async throws {
        let store = try ComposeFixture.store()
        let mail = MailModel(
            store: store, syncer: ScriptedSyncer(), attachments: FakeAttachmentCache(), sender: FakeMailSender(),
            drafts: .temporary())
        let compose = ComposeOpener(mail: mail).compose(nil)
        compose.to = "ada@example.com"
        let photo = HeldPhoto(FakeGmailServer.logo)
        let load = try #require(compose.attachPhotos([ComposeModel.PickedPhoto(type: .png, load: photo.load)]))

        try await mail.eraseAll()
        photo.release()
        await load.value

        #expect(!compose.isEditable)
        #expect(compose.attachments.isEmpty)
        #expect(mail.drafts.load() == nil)
    }

    @Test func signOutForgetsAWaitingLink() async throws {
        let mail = MailModel(store: try MailStore.inMemory(), syncer: ScriptedSyncer())
        let opener = ComposeOpener(mail: mail)
        opener.open(try link())
        try await mail.eraseAll()
        #expect(opener.pendingMailto == nil)
    }
}
