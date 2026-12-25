import GRDB
import PillarStore
import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// Where a tapped inbox row leads: the thread with this id (FR-18).
struct ThreadRoute: Hashable {
    let threadID: String
    /// Opened from search results: a thread out of the inbox is fetched from Gmail, or refreshed, as it opens
    /// (decision 0070).
    var fromSearch = false
}

/// The inbox list, under the search field. It renders from the store's observation only (`MailModel.threads`);
/// syncs run beside it. While the search has a word to look for, its results stand in for the list
/// (`SearchResultsView`).
struct InboxView: View {
    let mail: MailModel
    var accountID: String?
    @State private var parkedArchives = 0
    @State private var archiveRetryError = false
    /// What a pull to refresh runs, when not a plain sync.
    var onRefresh: (() async -> Void)?
    /// Asks Google again for access to Gmail, then syncs. The inbox offers it when the last sync failed for want
    /// of that access (`MailModel.offersGmailAccess`).
    var onGrantAccess: (() async -> Void)?
    /// Opens the compose sheet on a Reply, Reply All or Forward of a message in an open thread.
    var onReply: ((Draft.Kind, ThreadMessage) -> Void)?
    @State private var launchToInbox = ""
    @FocusState private var searchFieldFocused: Bool
    @Environment(\.threadTriage) private var triage
    @State private var pressedRow: PressedRow?
    @State private var swipeOffset: CGFloat = 0
    @State private var triageFailed = false
    @State private var selectedRoute: ThreadRoute?
    #if DEBUG
    @State private var inboxTouchRelease = ""
    #endif

    private struct PressedRow {
        let route: ThreadRoute
        let thread: InboxThread
        let triage: ThreadTriageActions?
        let threads: [InboxThread]
        let syncNote: String?
        let offersGmailAccess: Bool
    }

    private enum RowAction {
        case archive, trash

        init(offset: CGFloat) {
            self = offset > 0 ? .archive : .trash
        }

        var title: String { self == .archive ? "Archive" : "Move to Trash" }
        var icon: String { self == .archive ? "archivebox" : "trash" }
        var tint: Color { self == .archive ? Theme.tintFill : Theme.error }
        var foreground: Color { self == .archive ? Theme.onTint : .white }
    }

    /// Accessibility identifiers the UI tests find these by.
    enum ID {
        /// The list, in every state: the signed-in root the sign-in UI tests wait for.
        static let list = "root-view"
        static let firstSync = "inbox-first-sync"
        static let empty = "inbox-empty"
        static let failed = "inbox-failed"
        static let retry = "inbox-retry"
        static let grantAccess = "inbox-grant-access"
        static let syncError = "inbox-sync-error"
        static func row(_ threadID: String) -> String { "inbox-row-\(threadID)" }
    }

    var body: some View {
        @Bindable var search = mail.search

        // One search presentation across the list and the results it replaces.
        ZStack {
            if mail.search.showsResults {
                SearchResultsView(search: mail.search)
            } else {
                inbox
            }
        }
        .searchFocused($searchFieldFocused)
        .onChange(of: searchFieldFocused) { search.setEditing(searchFieldFocused) }
        .searchable(
            text: $search.text,
            isPresented: Binding(
                get: { search.isActive },
                set: { presented in
                    if presented {
                        search.setEditing(true)
                    } else {
                        searchFieldFocused = false
                        search.end()
                    }
                }
            ),
            placement: .automatic,
            prompt: "Search"
        )
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .redactNativeSearch(inProgress: search.isActive)
        .navigationTitle("Inbox")
        // Keep the same title height as the thread so iOS can't expand a collapsed large title during the push.
        .navigationBarTitleDisplayMode(.inline)
        // A minimized bar expands during the thread push, shifting the list beneath the transition.
        .toolbarMinimizationBehavior(.never, for: .navigationBar)
        .navigationDestination(for: ThreadRoute.self, destination: destination)
        .navigationDestination(item: $selectedRoute, destination: destination)
    }

    private var inbox: some View {
        let threads = pressedRow?.threads ?? mail.threads
        let syncNote = if let pressedRow { pressedRow.syncNote } else { mail.syncNote }
        let offersGmailAccess = pressedRow?.offersGmailAccess ?? mail.offersGmailAccess
        let triage = if let pressedRow { pressedRow.triage } else { self.triage }
        return List {
            if triage == nil, !threads.isEmpty {
                Label("Archive and Trash are available once your account is ready.", systemImage: "info.circle")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("inbox-triage-unavailable")
            }
            if let error = syncNote {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier(ID.syncError)
                // Over cached mail the note stands in for the placeholder, so it carries the placeholder's action.
                if offersGmailAccess { grantAccessButton }
            }
            // A reorder or banner can move the touched row. Hold its layout through the swipe or the thread push.
            ForEach(threads) { thread in
                let route = ThreadRoute(threadID: thread.id)
                let offset = pressedRow?.route == route ? swipeOffset : 0
                Button { selectedRoute = route } label: {
                    HStack(spacing: 8) {
                        // Black in a bug report's screenshot: senders, subject and snippet are mail.
                        InboxRow(thread: thread).redactedMail()
                        Image(systemName: "chevron.right")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }
                    .background(offset == 0 ? .clear : Theme.background)
                    .offset(x: offset)
                    .background {
                        if offset != 0 {
                            let action = RowAction(offset: offset)
                            SwiftUI.Label(action.title, systemImage: action.icon)
                                .labelStyle(.iconOnly)
                                .foregroundStyle(action.foreground)
                                .frame(width: min(abs(offset), 76))
                                .frame(maxHeight: .infinity)
                                .frame(maxWidth: .infinity, alignment: offset > 0 ? .leading : .trailing)
                                .background(action.tint)
                                // Swipe directions are physical, including with a right-to-left interface.
                                .environment(\.layoutDirection, .leftToRight)
                                .accessibilityHidden(true)
                        }
                    }
                    .clipped()
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier(ID.row(thread.id))
                .accessibilityActions {
                    if let triage {
                        Button(RowAction.archive.title) { apply(.archive, to: thread, using: triage) }
                        Button(RowAction.trash.title) { apply(.trash, to: thread, using: triage) }
                    }
                }
                .overlay {
                    InboxRowTouch {
                        guard pressedRow == nil, selectedRoute == nil else { return false }
                        pressedRow = PressedRow(
                            route: route, thread: thread, triage: triage, threads: threads,
                            syncNote: syncNote, offersGmailAccess: offersGmailAccess)
                        #if DEBUG
                        FakeGmailServer.releaseHeldHistoryOnInboxTouch()
                        #endif
                        return true
                    } onSwipe: { offset in
                        if let pressedRow, let triage = pressedRow.triage, triage == self.triage,
                           pressedRow.route == route { swipeOffset = offset }
                    } onFinish: { result in
                        guard let pressed = pressedRow, pressed.route == route else { return }
                        swipeOffset = 0
                        #if DEBUG
                        if result.isActivation, FakeGmailServer.holdsHistoryUntilInboxTouch {
                            let order = mail.threads.map(\.id).joined(separator: ",")
                            inboxTouchRelease = ";release-order=\(order);release-sync-error=\(mail.syncNote != nil)"
                        }
                        #endif
                        switch result {
                        case .tap:
                            selectedRoute = route
                        case .swipe(let offset):
                            pressedRow = nil
                            if let triage = pressed.triage, triage == self.triage {
                                apply(RowAction(offset: offset), to: pressed.thread, using: triage)
                            }
                        case .cancelled:
                            pressedRow = nil
                        }
                    }
                    .accessibilityHidden(true)
                }
            }
        }
        .listStyle(.plain)
        .accessibilityIdentifier(ID.list)
        #if DEBUG
        // The held-history fixtures also record what the model had received at finger-up.
        .accessibilityValue(launchToInbox + inboxTouchRelease)
        #endif
        .onAppear(perform: markLaunch)
        .onChange(of: mail.threads.isEmpty) { markLaunch() }
        .onDisappear {
            pressedRow = nil
            swipeOffset = 0
        }
        .alert("Conversation Couldn't Be Updated", isPresented: $triageFailed) {
            Button("OK", role: .cancel) {}
        }
        .overlay { if pressedRow == nil { placeholder } }
        .safeAreaInset(edge: .bottom) {
            if let accountID, parkedArchives > 0 {
                VStack(alignment: .leading, spacing: 8) {
                    Label("Some mail couldn’t be archived", systemImage: "exclamationmark.triangle")
                    if archiveRetryError {
                        Text("Couldn’t update the archive queue.")
                    }
                    Button("Retry Archives") {
                        do {
                            try mail.store.retryParkedArchives(accountID: accountID)
                            archiveRetryError = false
                            Task { await (onRefresh ?? mail.refresh)() }
                        } catch {
                            archiveRetryError = true
                        }
                    }
                }
                .font(.footnote)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
                .background(.regularMaterial)
            }
        }
        .task(id: accountID) {
            parkedArchives = 0
            archiveRetryError = false
            guard let accountID else { return }
            do {
                for try await count in MailStore.parkedArchiveCount(accountID: accountID).values(in: mail.store.reader) {
                    parkedArchives = count
                }
            } catch {
                // A later inbox appearance restarts the observation.
            }
        }
        .refreshable { await (onRefresh ?? mail.refresh)() }
    }

    private func apply(_ action: RowAction, to thread: InboxThread, using triage: ThreadTriageActions) {
        Task {
            do {
                switch action {
                case .archive: try await triage.archive(thread.id)
                case .trash: try await triage.moveToTrash(thread.id, visibleMessageIDs: thread.visibleMessageIDs)
                }
            } catch is CancellationError {
                // The account changed while the action was pending.
            } catch {
                triageFailed = true
            }
        }
    }

    private func destination(_ route: ThreadRoute) -> some View {
        ThreadView(
            model: ThreadModel(
                threadID: route.threadID, store: mail.store, attachments: mail.attachments,
                fetcher: route.fromSearch ? mail.threadFetcher : nil),
            remoteImageCache: mail.remoteImageCache, onReply: onReply)
    }

    /// NFR-1: the first time threads show, time the launch.
    private func markLaunch() {
        guard !mail.threads.isEmpty, let times = LaunchClock.inboxShown() else { return }
        launchToInbox = "launch-to-inbox-ms=\(LaunchClock.milliseconds(times.sinceProcessStart))"
            + ",\(LaunchClock.milliseconds(times.sinceAppInit))"
    }

    /// What shows in place of rows when there are none. Never shown over cached threads.
    @ViewBuilder private var placeholder: some View {
        switch mail.content {
        case .threads:
            EmptyView()
        case .firstSync:
            ProgressView("Getting your mail…")
                .accessibilityIdentifier(ID.firstSync)
        case .empty:
            ContentUnavailableView("No Mail", systemImage: "tray", description: Text("The inbox is empty."))
                .accessibilityIdentifier(ID.empty)
        case .failed(let message):
            ContentUnavailableView {
                Label(mail.failureTitle, systemImage: mail.needsGmailAccess ? "lock" : "wifi.exclamationmark")
                    .accessibilityIdentifier(ID.failed)
            } description: {
                Text(message)
            } actions: {
                if mail.offersGmailAccess { grantAccessButton.buttonStyle(.borderedProminent) }
                Button("Try Again") { Task { await mail.refresh() } }
                    .accessibilityIdentifier(ID.retry)
            }
        }
    }

    @ViewBuilder private var grantAccessButton: some View {
        if let onGrantAccess {
            Button("Give Pillar Access to Gmail") { Task { await onGrantAccess() } }
                .accessibilityIdentifier(ID.grantAccess)
        }
    }
}

private enum RowTouchResult {
    case tap, swipe(CGFloat), cancelled

    #if DEBUG
    var isActivation: Bool {
        switch self {
        case .tap, .swipe: true
        case .cancelled: false
        }
    }
    #endif
}

/// The row's Button handles accessibility and keyboard activation. Direct touches are observed on its
/// overlay so the pressed row survives an observation without taking the scroll view's pan gesture.
private struct InboxRowTouch: UIViewRepresentable {
    let onBegin: () -> Bool
    let onSwipe: (CGFloat) -> Void
    let onFinish: (RowTouchResult) -> Void

    func makeUIView(context: Context) -> UIView {
        let view = RowTouchView()
        let touch = RowTouchRecognizer()
        touch.cancelsTouchesInView = false
        touch.delaysTouchesBegan = false
        touch.delaysTouchesEnded = false
        view.addGestureRecognizer(touch)
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        guard let touch = view.gestureRecognizers?.first as? RowTouchRecognizer else { return }
        touch.onBegin = onBegin
        touch.onSwipe = onSwipe
        touch.onFinish = onFinish
    }
}

private final class RowTouchView: UIView {
    private var momentumEventTime: TimeInterval?

    private var scrollView: UIScrollView? {
        sequence(first: self as UIView, next: { $0.superview })
            .first { $0 is UIScrollView } as? UIScrollView
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let target = super.hitTest(point, with: event)
        // The scroll view can stop decelerating before the row recognizer receives touchesBegan.
        if target === self, let event, scrollView?.isDecelerating == true {
            momentumEventTime = event.timestamp
        }
        return target
    }

    func canBeginRowTouch(_ event: UIEvent) -> Bool {
        guard momentumEventTime != event.timestamp else { return false }
        guard let scrollView else { return true }
        return !scrollView.isDecelerating && !scrollView.isDragging
    }
}

private final class RowTouchRecognizer: UIGestureRecognizer {
    var onBegin: (() -> Bool)?
    var onSwipe: ((CGFloat) -> Void)?
    var onFinish: ((RowTouchResult) -> Void)?
    private var activeTouch: UITouch?
    private var origin = CGPoint.zero
    private var isSwiping = false

    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard activeTouch == nil, touches.count == 1, let touch = touches.first,
              let row = view as? RowTouchView, row.canBeginRowTouch(event), onBegin?() == true else {
            finish(.cancelled)
            return
        }
        activeTouch = touch
        origin = touch.location(in: nil)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let activeTouch, touches.contains(activeTouch) else { return }
        let movement = displacement(activeTouch)
        if !isSwiping {
            guard hypot(movement.dx, movement.dy) > 10 else { return }
            guard abs(movement.dx) > 2 * abs(movement.dy) else {
                finish(.cancelled)
                return
            }
            isSwiping = true
        }
        onSwipe?(movement.dx)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let activeTouch, touches.contains(activeTouch) else { return }
        let movement = displacement(activeTouch)
        if abs(movement.dx) >= 76, abs(movement.dx) > 2 * abs(movement.dy) {
            finish(.swipe(movement.dx))
        } else {
            let inside = view.map { $0.bounds.contains(activeTouch.location(in: $0)) } ?? false
            finish(!isSwiping && inside && hypot(movement.dx, movement.dy) <= 10 ? .tap : .cancelled)
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        finish(.cancelled)
    }

    override func reset() {
        if activeTouch != nil {
            activeTouch = nil
            onFinish?(.cancelled)
        }
        isSwiping = false
        super.reset()
    }

    private func displacement(_ touch: UITouch) -> CGVector {
        // Window coordinates keep scrolling from masking the distance the finger has travelled.
        let point = touch.location(in: nil)
        return CGVector(dx: point.x - origin.x, dy: point.y - origin.y)
    }

    private func finish(_ result: RowTouchResult) {
        if activeTouch != nil {
            activeTouch = nil
            onFinish?(result)
        }
        switch result {
        case .tap, .swipe: state = .recognized
        case .cancelled: state = .failed
        }
    }
}

/// One inbox row: senders, message count, date, subject and snippet, bold with a dot when unread.
struct InboxRow: View {
    let thread: InboxThread

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Circle()
                .fill(thread.isUnread ? Color.accentColor : .clear)
                .frame(width: 8, height: 8)
                .padding(.top, 6)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline) {
                    Text(thread.senderNames.joined(separator: ", "))
                        .fontWeight(thread.isUnread ? .semibold : .regular)
                        .lineLimit(1)
                    if thread.messageCount > 1 {
                        Text("\(thread.messageCount)")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(MessageText.listDate(thread.lastMessageDate))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Text(thread.subject.isEmpty ? "(no subject)" : thread.subject)
                    .font(.subheadline)
                    .fontWeight(thread.isUnread ? .semibold : .regular)
                    .lineLimit(1)
                Text(HTMLText.decodeEntities(thread.snippet))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(thread.isUnread ? "Unread" : "")
    }
}
