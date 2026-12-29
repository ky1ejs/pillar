import ComposeFeature
import MailFeature
import PillarAuth
import PillarAvatars
import PillarStore
import PillarSync
import PillarUI
import SwiftUI

/// The app's root: the sign-in screen when signed out, the main view when signed in, under the splash while the
/// sign-in starts.
struct RootView: View {
    let auth: AuthModel
    let mail: MailModel
    let composeOpener: ComposeOpener
    @Environment(\.pillarAnimates) private var pillarAnimates
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.mailRedactor) private var mailRedactor
    @State private var splashStart = Date.now
    @State private var splashDone = false
    #if DEBUG
    var onSplashDismissed: (() -> Void)?
    #endif

    enum Screen: Equatable {
        case main
        case starting
        case signIn
    }

    /// While the launch restore is out, a store with mail shows the inbox at once: the restore can wait on a token
    /// refresh from Google, and the inbox renders from the store alone (NFR-2). With no mail kept, the splash stays.
    static func screen(for state: AuthState, hasCachedMail: Bool) -> Screen {
        switch state {
        case .signedIn, .signedInCantRefresh: .main
        case .starting: hasCachedMail ? .main : .starting
        case .notConfigured, .signedOut, .signingIn: .signIn
        }
    }

    static func splashDismissalAnimation(animates: Bool, screen: Screen, hasInboxRows: Bool) -> Animation? {
        // An exiting splash still intercepts touches. Reveal ready rows in the same update that removes it.
        guard animates, screen != .main || !hasInboxRows else { return nil }
        return .easeOut(duration: 0.25)
    }

    private var screen: Screen {
        let hasCachedMail = mail.hasCachedMail && (auth.state != .starting || auth.canShowCachedMailAtLaunch)
        return Self.screen(for: auth.state, hasCachedMail: hasCachedMail)
    }

    var body: some View {
        let screen = screen
        ZStack {
            content(for: screen)
            if !splashDone {
                SplashView(start: splashStart)
                    .transition(.opacity)
                    .zIndex(1)
            }
        }
        .animation(Self.splashDismissalAnimation(
            animates: pillarAnimates, screen: screen, hasInboxRows: !mail.threads.isEmpty), value: splashDone)
        // The app doesn't start without the redaction that keeps mail out of bug report screenshots.
        .onAppear { requireMailRedaction(mailRedactor) }
        #if DEBUG
        .onChange(of: splashDone) {
            if splashDone { onSplashDismissed?() }
        }
        #endif
        // Companies in the inbox are looked up only while the app is in use (decision 0157). A push that launches the app
        // in the background shows no view, so it starts none.
        .onChange(of: scenePhase, initial: true) { mail.domainIcons?.isActive = scenePhase == .active }
        // Once there is a screen to show (a cached inbox needn't wait for the restore), the splash goes when no
        // letter is mid-fall (`SplashGate`).
        .task(id: screen == .starting) {
            guard screen != .starting, !splashDone else { return }
            let wait = SplashGate.wait(
                after: Date.now.timeIntervalSince(splashStart), animates: pillarAnimates && !reduceMotion
            )
            if wait > 0 {
                try? await Task.sleep(for: .seconds(wait))
                guard !Task.isCancelled else { return }
            }
            splashDone = true
        }
    }

    @ViewBuilder private func content(for screen: Screen) -> some View {
        // One branch for the main view, so it stays (with any thread pushed) when the restore answers.
        switch screen {
        case .main:
            MainView(auth: auth, mail: mail, composeOpener: composeOpener)
        case .starting:
            Theme.background.ignoresSafeArea()
        case .signIn:
            SignInView(state: auth.state) {
                Task { await auth.signIn() }
            }
        }
    }
}

/// The signed-in screen: the inbox, with Settings and New Mail in its toolbar.
struct MainView: View {
    let auth: AuthModel
    let mail: MailModel
    let composeOpener: ComposeOpener
    @Environment(\.scenePhase) private var scenePhase
    @State private var showsSettings = false
    /// True only while Settings fully covers the mail, so a bug report's screenshot shows Settings unmarked.
    @State private var settingsCoversMail = false
    /// The compose sheet, while it is up.
    @State private var compose: ComposeModel?
    /// Whether the compose sheet is on screen. `compose` can be set while it waits for another sheet to go, and it then
    /// has no dismissal to wait for.
    @State private var composeIsUp = false
    /// True only while the compose sheet fully covers the mail, as `settingsCoversMail` for Settings.
    @State private var composeCoversMail = false
    /// What the kept-draft dialog's choices open. The buttons read it when tapped, so a `mailto:` link that arrives
    /// with the dialog up takes it over.
    @State private var draftOffer = DraftOffer(reply: nil)
    @State private var offersDraft = false
    @State private var showsDiscardError = false
    #if DEBUG
    @State private var swipeFeedback = ProcessInfo.processInfo.arguments.contains("--pillar-record-inbox-swipe-feedback")
        ? RecordingInboxSwipeFeedback() : nil
    #endif

    static let settingsButton = "settings-button"
    static let composeButton = "compose-button"

    var body: some View {
        let triage = auth.mailAccountID.map { ThreadTriageActions(auth: auth, mail: mail, accountID: $0) }
        NavigationStack {
            InboxView(mail: mail, accountID: auth.mailAccountID,
                      onRefresh: pullToRefresh, onGrantAccess: grantGmailAccess, onReply: startReply)
                .safeAreaInset(edge: .bottom) {
                    if !mail.outgoingNotes.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(mail.outgoingNotes, id: \.self) { note in
                                Label(note, systemImage: "tray")
                            }
                        }
                        .font(.footnote)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.bar)
                        .accessibilityIdentifier("outgoing-mail-status")
                    }
                }
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Settings", systemImage: "gearshape") { showsSettings = true }
                            .accessibilityIdentifier(Self.settingsButton)
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("New Mail", systemImage: "square.and.pencil", action: startCompose)
                            .accessibilityIdentifier(Self.composeButton)
                    }
                }
        }
        .environment(\.threadTriage, triage)
        #if DEBUG
        .transformEnvironment(\.inboxSwipeFeedback) { feedback in
            if let swipeFeedback { feedback = swipeFeedback }
        }
        #endif
        .environment(\.mailIsCovered, settingsCoversMail || composeCoversMail)
        .confirmationDialog(
            DraftOffer.title(unconfirmed: mail.drafts.load(in: mail.store)?.unconfirmed == true),
            isPresented: $offersDraft, titleVisibility: .visible
        ) {
            Button("Continue Draft") { compose = draftOffer.continueDraft(with: composeOpener) }
            Button("Discard Draft", role: .destructive) {
                do {
                    compose = try draftOffer.discardDraft(with: composeOpener)
                } catch {
                    showsDiscardError = true
                }
            }
        }
        .alert("Couldn’t discard draft", isPresented: $showsDiscardError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("The draft is still here. Try discarding it again.")
        }
        .environment(\.mailtoArrivals, composeOpener.mailtoArrivals)
        .sheet(item: $compose, onDismiss: composeDismissed) { model in
            ComposeView(model: model) { compose = nil }
                .onAppear { composeIsUp = true }
                .onSheetCovering { composeCoversMail = $0 }
        }
        .onChange(of: compose == nil) {
            guard compose == nil else { return }
            composeCoversMail = false
            // Its "Suggest from Contacts" row may have asked for access, which the avatars use too.
            mail.contactPhotos?.checkAccess()
        }
        // Access can have changed in iOS Settings meanwhile.
        .onChange(of: scenePhase) { if scenePhase == .active { mail.contactPhotos?.checkAccess() } }
        // Once per sign-in, once the launch restore has answered: until then no token can be had. The stack
        // stays while threads are pushed on it.
        .task(id: auth.state == .starting) {
            if auth.state != .starting { await mail.refresh() }
        }
        .sheet(isPresented: $showsSettings, onDismiss: openPendingMailto) {
            SettingsView(auth: auth, contactPhotos: mail.contactPhotos)
                .onSheetCovering { settingsCoversMail = $0 }
        }
        .onChange(of: showsSettings) { if !showsSettings { settingsCoversMail = false } }
        .onChange(of: composeOpener.mailtoArrivals, initial: true) { openPendingMailto() }
        // Outside the sheets, so compose's avatars have them too.
        .environment(\.contactPhotos, mail.contactPhotos)
        .environment(\.domainIcons, mail.domainIcons)
    }

    /// New Mail: offers the kept draft when there is one, else opens a new mail.
    private func startCompose() {
        if mail.drafts.load(in: mail.store) != nil {
            offer(DraftOffer(reply: nil))
        } else {
            compose = composeOpener.compose(nil)
        }
    }

    /// Reply, Reply All or Forward from a thread: as New Mail, the kept draft is offered first, since compose keeps
    /// one draft.
    private func startReply(_ kind: Draft.Kind, _ item: ThreadMessage) {
        if mail.drafts.load(in: mail.store) != nil {
            offer(DraftOffer(reply: (kind, item)))
        } else {
            compose = composeOpener.reply(kind, to: item)
        }
    }

    private func offer(_ offer: DraftOffer) {
        draftOffer = offer
        offersDraft = true
    }

    /// Opens the `mailto:` link waiting, if any: as New Mail, the kept draft is offered first. A sheet in the way is
    /// closed, keeping its draft, and the link opens once it has gone; one that can't close yet keeps the link waiting.
    private func openPendingMailto() {
        guard composeOpener.pendingMailto != nil else { return }
        if showsSettings {
            showsSettings = false
        } else if let open = compose, composeIsUp {
            guard open.canStepAside else { return }
            open.close()
            compose = nil
        } else if let link = composeOpener.takePendingMailto() {
            // A compose sheet still waiting to show gives way to the newer link.
            compose?.close()
            compose = nil
            if mail.drafts.load(in: mail.store) != nil {
                offer(DraftOffer(reply: nil, mailto: link))
            } else {
                compose = composeOpener.compose(link)
            }
        }
    }

    private func composeDismissed() {
        composeIsUp = false
        openPendingMailto()
    }

    /// Pull to refresh. While the launch restore is out no token can be had, so the pull ends without a sync
    /// rather than report Gmail unreachable: the first sync runs once the restore answers.
    func pullToRefresh() async {
        if auth.state != .starting { await mail.refresh() }
    }

    /// The inbox's "Give Pillar Access to Gmail": Google's add-scopes sheet, then a sync once access is granted
    /// (`MailModel.grantGmailAccess`).
    func grantGmailAccess() async {
        await mail.grantGmailAccess(googleListedTheScope: auth.googleListsGmailAccess) {
            await auth.requestGmailAccess()
        }
    }
}

extension ComposeOpener {
    /// The compose of `mail`, whose sign-out closes it. The app builds its opener here, as do the tests of the mail and
    /// compose together.
    convenience init(mail: MailModel) {
        self.init(
            store: mail.store, sender: mail.sender, drafts: mail.drafts, attachments: mail.attachments,
            contacts: mail.contacts, installHooks: mail.setComposeHooks(close:forgetLink:))
    }
}
