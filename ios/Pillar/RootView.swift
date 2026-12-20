import PillarStore
import SwiftUI

/// The app's root: the sign-in screen when signed out, the main view when signed in, under the splash while the
/// sign-in starts.
struct RootView: View {
    let auth: AuthModel
    let mail: MailModel
    @Environment(\.pillarAnimates) private var pillarAnimates
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var splashStart = Date.now
    @State private var splashDone = false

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

    private var screen: Screen { Self.screen(for: auth.state, hasCachedMail: mail.hasCachedMail) }

    var body: some View {
        ZStack {
            content
            if !splashDone {
                SplashView(start: splashStart)
                    .transition(.opacity)
                    .zIndex(1)
            }
        }
        .animation(pillarAnimates ? .easeOut(duration: 0.25) : nil, value: splashDone)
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

    @ViewBuilder private var content: some View {
        // One branch for the main view, so it stays (with any thread pushed) when the restore answers.
        switch screen {
        case .main:
            MainView(auth: auth, mail: mail)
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
    @State private var showsSettings = false
    /// True only while Settings fully covers the mail, so a bug report's screenshot shows Settings unmarked.
    @State private var settingsCoversMail = false
    /// The compose sheet, while it is up.
    @State private var compose: ComposeModel?
    /// True only while the compose sheet fully covers the mail, as `settingsCoversMail` for Settings.
    @State private var composeCoversMail = false
    /// Asks whether to carry on with the kept draft.
    @State private var offersDraft = false
    /// The reply or forward to open if Kyle discards the kept draft, while `offersDraft` asks; nil for a new mail.
    /// Set only by `startReply` and cleared by `startCompose` and the dialog's buttons, so the buttons never depend
    /// on SwiftUI running their action before the dialog's close is seen.
    @State private var waitingReply: ComposeModel?

    static let settingsButton = "settings-button"
    static let composeButton = "compose-button"

    var body: some View {
        NavigationStack {
            InboxView(mail: mail, onRefresh: pullToRefresh, onGrantAccess: grantGmailAccess, onReply: startReply)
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
        .environment(\.mailIsCovered, settingsCoversMail || composeCoversMail)
        .confirmationDialog("Carry on with your unsent mail?", isPresented: $offersDraft, titleVisibility: .visible) {
            Button("Continue Draft") {
                compose = mail.compose(mail.drafts.load())
                waitingReply = nil
            }
            Button("Discard Draft", role: .destructive) {
                mail.drafts.delete()
                compose = waitingReply ?? mail.compose(nil)
                waitingReply = nil
            }
        }
        .sheet(item: $compose) { model in
            ComposeView(model: model) { compose = nil }
                .onSheetCovering { composeCoversMail = $0 }
        }
        .onChange(of: compose == nil) { if compose == nil { composeCoversMail = false } }
        // Once per sign-in, once the launch restore has answered: until then no token can be had. The stack
        // stays while threads are pushed on it.
        .task(id: auth.state == .starting) {
            if auth.state != .starting { await mail.refresh() }
        }
        .sheet(isPresented: $showsSettings) {
            SettingsView(auth: auth)
                .onSheetCovering { settingsCoversMail = $0 }
        }
        .onChange(of: showsSettings) { if !showsSettings { settingsCoversMail = false } }
    }

    /// New Mail: offers the kept draft when there is one, else opens a new mail.
    private func startCompose() {
        waitingReply = nil
        if mail.drafts.load() != nil {
            offersDraft = true
        } else {
            compose = mail.compose(nil)
        }
    }

    /// Reply, Reply All or Forward from a thread: as New Mail, the kept draft is offered first, since compose keeps
    /// one draft.
    private func startReply(_ kind: Draft.Kind, _ item: ThreadMessage) {
        let reply = mail.reply(kind, to: item)
        if mail.drafts.load() != nil {
            waitingReply = reply
            offersDraft = true
        } else {
            compose = reply
        }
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
