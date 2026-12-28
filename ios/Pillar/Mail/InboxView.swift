import GRDB
import PillarAvatars
import PillarStore
import PillarSync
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
    @Environment(\.inboxSwipeFeedback) private var swipeFeedback
    @State private var pressedRow: PressedRow?
    @State private var swipeOffset: CGFloat = 0
    @State private var departures: [SwipeDeparture] = []
    @State private var lastRemovedDeparture: UUID?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var triageFailed = false
    @State private var selectedRoute: ThreadRoute?
    @State private var showsSnoozed = false
    @State private var isSelecting = false
    @State private var selectedIDs: Set<String> = []
    @State private var isApplyingEdit = false
    @State private var editFailed = false
    #if DEBUG
    @State private var inboxTouchRelease = ""
    @State private var swipeTestTransitions: [String] = []
    private let testsOverlappingSwipes = ProcessInfo.processInfo.arguments.contains("--pillar-test-overlapping-swipes")
    private let recordsScrollPan = ProcessInfo.processInfo.arguments.contains("--pillar-test-scroll-pan")

    private var recordedSwipeFeedback: String {
        guard let recorder = swipeFeedback as? RecordingInboxSwipeFeedback else { return "" }
        let styles = recorder.requests.map { String($0.rawValue) }.joined(separator: ",")
        return ";swipe-feedback=[\(styles)]"
    }
    #endif

    private struct PressedRow {
        let route: ThreadRoute
        let thread: InboxThread
        let triage: ThreadTriageActions?
        var threads: [InboxThread]
        let syncNote: String?
        let offersGmailAccess: Bool
        var swipeFeedback = InboxSwipe.Feedback()
    }

    private struct SwipeDeparture {
        let id = UUID()
        let thread: InboxThread
        var index: Int
        let width: CGFloat
        var offset: CGFloat
        var didSlide = false
        var isInStore: Bool?
        var membership: AnyDatabaseCancellable?
    }

    private enum RowAction {
        case archive, trash

        init(offset: CGFloat) {
            self = offset > 0 ? .archive : .trash
        }

        var title: String { self == .archive ? "Archive" : "Move to Trash" }
        var shortTitle: String { self == .archive ? "Archive" : "Trash" }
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
        .toolbar {
            if accountID != nil, triage != nil, !search.isActive, isSelecting || !mail.threads.isEmpty {
                ToolbarItem(placement: .topBarLeading) {
                    Button(isSelecting ? "Done" : "Select") {
                        if isSelecting {
                            endSelection()
                        } else {
                            isSelecting = true
                        }
                    }
                    .accessibilityIdentifier("inbox-select")
                    .disabled(isApplyingEdit)
                }
            }
            if triage != nil, !search.isActive, !isSelecting {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Snoozed", systemImage: "clock") { showsSnoozed = true }
                        .accessibilityIdentifier("inbox-snoozed")
                }
            }
            if accountID != nil, triage != nil, isSelecting {
                ToolbarItemGroup(placement: .bottomBar) {
                    Button("Archive", systemImage: "archivebox") { apply(.archive) }
                        .disabled(selectedIDs.isEmpty || isApplyingEdit)
                        .accessibilityIdentifier("inbox-bulk-archive")
                    Spacer()
                    labelMenu
                    Spacer()
                    Button("Trash", systemImage: "trash", role: .destructive) { apply(.trash) }
                        .disabled(selectedIDs.isEmpty || isApplyingEdit)
                        .accessibilityIdentifier("inbox-bulk-trash")
                }
            }
        }
        .onChange(of: accountID) { if isSelecting { endSelection() } }
        .onChange(of: search.isActive) { if search.isActive { endSelection() } }
        .onChange(of: mail.threads) {
            guard isSelecting else { return }
            selectedIDs.formIntersection(mail.threads.map(\.id))
        }
        .alert("Conversations Couldn't Be Updated", isPresented: $editFailed) {
            Button("OK", role: .cancel) {}
        }
        // Keep the same title height as the thread so iOS can't expand a collapsed large title during the push.
        .navigationBarTitleDisplayMode(.inline)
        // A minimized bar expands during the thread push, shifting the list beneath the transition.
        .toolbarMinimizationBehavior(.never, for: .navigationBar)
        .navigationDestination(isPresented: $showsSnoozed) {
            if let triage { SnoozedView(actions: triage, onRefresh: onRefresh) }
        }
        .navigationDestination(for: ThreadRoute.self, destination: destination)
        .navigationDestination(item: $selectedRoute, destination: destination)
    }

    private var inbox: some View {
        let liveRows = pressedRow?.threads ?? mail.threads
        var threads = liveRows
        // Keep the sliding rows stable until each can be removed from the List's data.
        for departure in departures {
            threads.removeAll { $0.id == departure.thread.id }
        }
        for departure in departures.sorted(by: { $0.index < $1.index }) {
            threads.insert(departure.thread, at: min(departure.index, threads.count))
        }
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
                let departing = departures.first { $0.thread.id == thread.id }
                let pressed = !isSelecting && pressedRow?.route == route
                let offset = departing?.offset ?? (pressed ? swipeOffset : 0)
                let armed = departing != nil || (pressed && pressedRow?.swipeFeedback.isArmed == true)
                let reachedEdge = departing.map { abs($0.offset) >= $0.width } ?? false
                Button { activate(route) } label: {
                    HStack(spacing: 8) {
                        // Black in a bug report's screenshot: senders, subject and snippet are mail.
                        InboxRow(thread: thread).redactedMail()
                        if isSelecting {
                            let selected = selectedIDs.contains(thread.id)
                            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                .font(.title3)
                                .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                                .accessibilityHidden(true)
                        } else {
                            Image(systemName: "chevron.right")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.tertiary)
                                .accessibilityHidden(true)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity)
                    .background(offset == 0 ? .clear : Theme.background)
                    .offset(x: offset)
                    .background {
                        if offset != 0 {
                            swipeBackground(offset: offset, armed: armed)
                                .opacity(reachedEdge ? 0 : 1)
                        }
                    }
                    .clipped()
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .listRowInsets(EdgeInsets())
                .accessibilityHidden(departing != nil)
                .accessibilityIdentifier(ID.row(thread.id))
                .accessibilityAddTraits(isSelecting && selectedIDs.contains(thread.id) ? .isSelected : [])
                .accessibilityActions {
                    if let triage, !isSelecting {
                        Button(RowAction.archive.title) { apply(.archive, to: thread, using: triage) }
                        Button(RowAction.trash.title) { apply(.trash, to: thread, using: triage) }
                    }
                }
                .overlay {
                    InboxRowTouch {
                        guard pressedRow == nil, selectedRoute == nil, departing == nil else { return false }
                        pressedRow = PressedRow(
                            route: route, thread: thread, triage: triage, threads: liveRows,
                            syncNote: syncNote, offersGmailAccess: offersGmailAccess)
                        #if DEBUG
                        FakeGmailServer.releaseHeldHistoryOnInboxTouch()
                        if testsOverlappingSwipes { finishDepartures() }
                        #endif
                        return true
                    } onSwipe: { offset, armed in
                        guard !isSelecting, let pressedRow, let triage = pressedRow.triage,
                              triage == self.triage, pressedRow.route == route else { return false }
                        swipeOffset = offset
                        self.pressedRow?.swipeFeedback.update(isArmed: armed, using: swipeFeedback)
                        return true
                    } onFinish: { result in
                        guard let pressed = pressedRow, pressed.route == route else { return }
                        #if DEBUG
                        if result.isActivation, FakeGmailServer.holdsHistoryUntilInboxTouch {
                            let order = mail.threads.map(\.id).joined(separator: ",")
                            inboxTouchRelease = ";release-order=\(order);release-sync-error=\(mail.syncNote != nil)"
                        }
                        #endif
                        switch result {
                        case .tap:
                            activate(route)
                        case .swipe(let offset, let width):
                            if !isSelecting, let triage = pressed.triage, triage == self.triage {
                                let departureID = beginDeparture(pressed, offset: offset, width: width, rows: threads)
                                apply(RowAction(offset: offset), to: pressed.thread, using: triage, departureID: departureID)
                                if departureID != nil {
                                    swipeOffset = 0
                                    pressedRow = nil
                                    return
                                }
                            }
                            finishSwipe()
                        case .cancelled:
                            finishSwipe()
                        }
                    }
                    #if DEBUG
                    .tracingScrollPan(recordsScrollPan ? { swipeTestTransitions.append($0) } : nil)
                    #endif
                    .accessibilityHidden(true)
                }
            }
        }
        .listStyle(.plain)
        // Scope the native layout animation to a swipe that removes an actual list item.
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.3), value: lastRemovedDeparture)
        .environment(\.defaultMinListRowHeight, 0)
        .accessibilityIdentifier(ID.list)
        #if DEBUG
        // The held-history fixtures also record what the model had received at finger-up.
        .accessibilityValue(launchToInbox + inboxTouchRelease + swipeTestTransitions.joined() + recordedSwipeFeedback)
        #endif
        .onAppear(perform: markLaunch)
        .onChange(of: departures.map(\.id)) { previous, current in
            for id in current where !previous.contains(id) { slideDeparture(id) }
        }
        .onChange(of: mail.threads) { finishDepartures() }
        .onChange(of: mail.threads.isEmpty) { markLaunch() }
        .onDisappear {
            pressedRow = nil
            swipeOffset = 0
            for departure in departures { departure.membership?.cancel() }
            departures = []
        }
        .alert("Conversation Couldn't Be Updated", isPresented: $triageFailed) {
            Button("OK", role: .cancel) {}
        }
        .overlay { if pressedRow == nil, departures.isEmpty { placeholder } }
        .safeAreaInset(edge: .bottom) {
            if let accountID, parkedArchives > 0 {
                VStack(alignment: .leading, spacing: 8) {
                    Label("Some mailbox edits couldn’t be synced", systemImage: "exclamationmark.triangle")
                    if archiveRetryError {
                        Text("Couldn’t update the mailbox edit queue.")
                    }
                    Button("Retry Mailbox Edits") {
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

    private func swipeBackground(offset: CGFloat, armed: Bool) -> some View {
        let action = RowAction(offset: offset)
        return GeometryReader { geometry in
            let reveal = min(abs(offset), geometry.size.width)
            let labelWidth = min(reveal, 132)
            VStack(spacing: 3) {
                Image(systemName: armed ? "checkmark.circle.fill" : action.icon)
                    .font(.body.weight(.semibold))
                Text(action.shortTitle)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            .foregroundStyle(action.foreground)
            .padding(.horizontal, 5)
            .frame(width: max(0, labelWidth))
            .frame(maxHeight: .infinity)
            .opacity(min(1, max(0, (reveal - 24) / 44)))
            .frame(width: reveal)
            .frame(maxWidth: .infinity, alignment: offset > 0 ? .leading : .trailing)
            .background(action.tint)
        }
        // Swipe directions are physical, including with a right-to-left interface.
        .environment(\.layoutDirection, .leftToRight)
        .accessibilityHidden(true)
    }

    private func finishSwipe() {
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.19)) {
            swipeOffset = 0
        }
        pressedRow = nil
    }

    private func beginDeparture(_ pressed: PressedRow, offset: CGFloat, width: CGFloat, rows: [InboxThread]) -> UUID? {
        guard !reduceMotion, let index = rows.firstIndex(where: { $0.id == pressed.thread.id }) else { return nil }
        // A reply already in the inbox can keep the conversation visible after Trash.
        if offset < 0, let live = mail.threads.first(where: { $0.id == pressed.thread.id }),
           !live.visibleMessageIDs.isSubset(of: pressed.thread.visibleMessageIDs) { return nil }
        let departure = SwipeDeparture(thread: pressed.thread, index: index, width: width, offset: offset)
        #if DEBUG
        if testsOverlappingSwipes, let earlier = departures.last {
            swipeTestTransitions.append(";committed=\(departure.thread.id);departing=\(earlier.thread.id)")
        }
        #endif
        departures.append(departure)
        #if DEBUG
        if testsOverlappingSwipes { finishDepartures() }
        #endif
        return departure.id
    }

    private func slideDeparture(_ id: UUID) {
        guard let index = departures.firstIndex(where: { $0.id == id }) else { return }
        let departure = departures[index]
        withAnimation(.easeOut(duration: 0.16), completionCriteria: .removed) {
            departures[index].offset = departure.offset > 0 ? departure.width : -departure.width
        } completion: {
            guard let index = departures.firstIndex(where: { $0.id == id }) else { return }
            departures[index].didSlide = true
            finishDepartures()
        }
    }

    private func finishDepartures() {
        for id in departures.map(\.id) {
            guard let departure = departures.first(where: { $0.id == id }), departure.didSlide else { continue }
            let live = mail.threads.first { $0.id == departure.thread.id }
            guard InboxSwipe.canFinishDeparture(isInStore: departure.isInStore, isVisible: live != nil) else { continue }
            // A second finger can hold a snapshot while the first row slides. Apply the
            // same deletion to that snapshot so the List sees one removal of this ID.
            #if DEBUG
            if testsOverlappingSwipes {
                // Hold the two fixture removals until the other gesture reaches the
                // phase being tested, independent of XCTest event delivery latency.
                if departure.thread.id == "t-lunch", pressedRow?.thread.id != "t-alias" { continue }
                if departure.thread.id == "t-news", !departures.contains(where: { $0.thread.id == "t-garden" }) { continue }
                if let pressedRow, live == nil {
                    swipeTestTransitions.append(";removed=\(departure.thread.id);holding=\(pressedRow.thread.id)")
                }
            }
            #endif
            if let index = pressedRow?.threads.firstIndex(where: { $0.id == departure.thread.id }) {
                if let live {
                    pressedRow?.threads[index] = live
                } else {
                    pressedRow?.threads.remove(at: index)
                }
            }
            departure.membership?.cancel()
            departures.removeAll { $0.id == departure.id }
            if live == nil {
                lastRemovedDeparture = departure.id
                for index in departures.indices where departures[index].index > departure.index {
                    departures[index].index -= 1
                }
            }
        }
    }

    private func updateDeparture(_ id: UUID, isInStore: Bool) {
        guard let index = departures.firstIndex(where: { $0.id == id }) else { return }
        departures[index].isInStore = isInStore
        finishDepartures()
    }

    private func apply(
        _ action: RowAction, to thread: InboxThread, using triage: ThreadTriageActions, departureID: UUID? = nil
    ) {
        Task {
            do {
                switch action {
                case .archive: try await triage.archive(thread.id)
                case .trash: try await triage.moveToTrash(thread.id, visibleMessageIDs: thread.visibleMessageIDs)
                }
                if let departureID, let index = departures.firstIndex(where: { $0.id == departureID }) {
                    departures[index].membership = MailStore.inboxMembership(thread.id).start(in: mail.store.reader) { _ in
                        departures.removeAll { $0.id == departureID }
                    } onChange: { isInStore in
                        updateDeparture(departureID, isInStore: isInStore)
                    }
                }
            } catch {
                departures.removeAll { $0.id == departureID }
                if !(error is CancellationError) { triageFailed = true }
            }
        }
    }

    private var bulkLabels: [PillarStore.Label] { mail.userLabels.filter { !$0.isManagedSnoozed } }

    private var labelMenu: some View {
        Menu("Labels", systemImage: "tag") {
            Menu("Add Label", systemImage: "plus") { labelButtons(add: true) }
            Menu("Remove Label", systemImage: "minus") { labelButtons(add: false) }
        }
        .accessibilityIdentifier("inbox-bulk-labels")
        .disabled(bulkLabels.isEmpty || selectedIDs.isEmpty || isApplyingEdit)
    }

    private func labelButtons(add: Bool) -> some View {
        ForEach(bulkLabels) { label in
            Button(label.name) { apply(.label(id: label.id, add: add)) }
        }
    }

    private func activate(_ route: ThreadRoute) {
        if isSelecting {
            pressedRow = nil
            guard !isApplyingEdit, mail.threads.contains(where: { $0.id == route.threadID }) else { return }
            if selectedIDs.remove(route.threadID) == nil { selectedIDs.insert(route.threadID) }
        } else {
            selectedRoute = route
        }
    }

    private func endSelection() {
        isSelecting = false
        selectedIDs.removeAll()
        pressedRow = nil
    }

    private func apply(_ edit: BulkMailboxEdit) {
        guard isSelecting, let accountID, accountID == triage?.auth.mailAccountID,
              !selectedIDs.isEmpty, !isApplyingEdit else { return }
        let ids = selectedIDs
        isApplyingEdit = true
        Task {
            defer { isApplyingEdit = false }
            do {
                try await mail.syncer.bulkEdit(threadIDs: ids, accountID: accountID, edit: edit)
                endSelection()
                switch edit {
                case .archive: await mail.search.refreshInboxResults()
                case .trash: await mail.search.refreshAfterTrash(threadIDs: ids)
                case .label: break
                }
            } catch is CancellationError {
                endSelection()
            } catch {
                editFailed = true
            }
        }
    }

    private func destination(_ route: ThreadRoute) -> some View {
        ThreadView(
            model: mail.thread(for: route),
            remoteImageCache: mail.remoteImageCache, keptPages: mail.keptPages, onReply: onReply)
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

enum InboxSwipe {
    /// Wait for the inbox observation to catch up, including when the original message IDs return.
    static func canFinishDeparture(isInStore: Bool?, isVisible: Bool) -> Bool {
        isInStore == isVisible
    }

    struct Arming {
        private static let sampleWindow: TimeInterval = 0.08
        private static let fastSpeed: CGFloat = 280

        private var previousTravel: CGFloat = 0
        private var previousTime: TimeInterval
        private var lastFastTime: TimeInterval?
        private var fastDirection: FloatingPointSign?

        init(timestamp: TimeInterval) {
            previousTime = timestamp
        }

        /// A fast outward sample can earn the shorter distance for this direction.
        /// Holding or easing back within that distance keeps the checkmark steady.
        mutating func update(horizontalTravel: CGFloat, rowWidth: CGFloat, timestamp: TimeInterval) -> Bool {
            let elapsed = timestamp - previousTime
            let delta = horizontalTravel - previousTravel
            let direction = horizontalTravel.sign
            if previousTravel.sign != direction || (delta != 0 && delta.sign != direction) {
                lastFastTime = nil
            }
            previousTime = timestamp
            previousTravel = horizontalTravel

            let travel = abs(horizontalTravel)
            let outwardTravel = min(abs(delta), travel)
            if elapsed > 0, elapsed <= Self.sampleWindow, delta.sign == direction,
               outwardTravel >= Self.fastSpeed * elapsed {
                lastFastTime = timestamp
            }
            guard rowWidth > 0, travel >= rowWidth * 0.26 else {
                fastDirection = nil
                return false
            }
            if fastDirection != direction { fastDirection = nil }
            // A sample may cross the floor while the finger is already easing off its peak speed.
            if let lastFastTime, timestamp - lastFastTime <= Self.sampleWindow {
                fastDirection = direction
            }
            return fastDirection != nil || travel >= rowWidth * 0.30
        }
    }

    struct Feedback {
        private(set) var isArmed = false

        @MainActor mutating func update(isArmed: Bool, using feedback: any InboxSwipeFeedback) {
            guard self.isArmed != isArmed else { return }
            self.isArmed = isArmed
            feedback.impact(isArmed ? .light : .soft)
        }
    }
}

enum RowTouchResult {
    case tap, swipe(CGFloat, CGFloat), cancelled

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
/// overlay so the pressed row survives an observation. Confirmed horizontal swipes pause the list's touch pan.
private struct InboxRowTouch: UIViewRepresentable {
    let onBegin: () -> Bool
    let onSwipe: (CGFloat, Bool) -> Bool
    let onFinish: (RowTouchResult) -> Void
    #if DEBUG
    var onScrollPanTrace: ((String) -> Void)?

    func tracingScrollPan(_ trace: ((String) -> Void)?) -> Self {
        var touch = self
        touch.onScrollPanTrace = trace
        return touch
    }
    #endif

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
        #if DEBUG
        touch.onScrollPanTrace = onScrollPanTrace
        #endif
    }

    static func dismantleUIView(_ view: UIView, coordinator: ()) {
        (view.gestureRecognizers?.first as? RowTouchRecognizer)?.releaseScrollPan()
    }
}

final class RowTouchView: UIView {
    private var momentumEventTime: TimeInterval?

    var scrollView: UIScrollView? {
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

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            (gestureRecognizers?.first as? RowTouchRecognizer)?.releaseScrollPan()
        }
    }
}

final class RowTouchRecognizer: UIGestureRecognizer {
    private static let touchSlop: CGFloat = 10
    private static let directionRatio: CGFloat = 1.125
    private static let ambiguousDragLimit: CGFloat = 18

    var onBegin: (() -> Bool)?
    var onSwipe: ((CGFloat, Bool) -> Bool)?
    var onFinish: ((RowTouchResult) -> Void)?
    private var activeTouch: UITouch?
    private var origin = CGPoint.zero
    private var initialBounds = CGRect.zero
    private var isSwiping = false
    private var leftTapSlop = false
    private var arming: InboxSwipe.Arming?
    private weak var pausedScrollPan: UIPanGestureRecognizer?
    #if DEBUG
    var onScrollPanTrace: ((String) -> Void)?
    private var scrollPanSamples: [(offset: CGFloat, enabled: Bool)] = []
    #endif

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
        arming = InboxSwipe.Arming(timestamp: touch.timestamp)
        initialBounds = row.convert(row.bounds, to: nil)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let activeTouch, touches.contains(activeTouch) else { return }
        let movement = displacement(activeTouch)
        let isBeginningSwipe = !isSwiping
        if isBeginningSwipe {
            let horizontal = abs(movement.dx)
            let vertical = abs(movement.dy)
            let distance = hypot(horizontal, vertical)
            guard distance > Self.touchSlop else { return }
            leftTapSlop = true
            guard horizontal > vertical * Self.directionRatio else {
                // Give a near-diagonal first sample room to settle. Yield to vertical and
                // persistently ambiguous drags before they can turn into mail actions.
                if vertical > horizontal * Self.directionRatio || distance >= Self.ambiguousDragLimit {
                    finish(.cancelled)
                }
                return
            }
        }
        guard onSwipe?(movement.dx, isArmed(horizontalTravel: movement.dx, timestamp: activeTouch.timestamp)) == true else {
            finish(.cancelled)
            return
        }
        isSwiping = true
        guard let scroll = (view as? RowTouchView)?.scrollView else { return }
        let pan = scroll.panGestureRecognizer
        if isBeginningSwipe, pan.isEnabled {
            // Disable only the touch pan, so the list can still maintain its layout and scroll anchor.
            pausedScrollPan = pan
            pan.isEnabled = false
        }
        #if DEBUG
        if onScrollPanTrace != nil {
            scrollPanSamples.append((scroll.contentOffset.y, pan.isEnabled))
        }
        #endif
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let activeTouch, touches.contains(activeTouch) else { return }
        let movement = displacement(activeTouch)
        if isSwiping, let width = view?.bounds.width, isArmed(horizontalTravel: movement.dx, timestamp: activeTouch.timestamp),
           onSwipe?(movement.dx, true) == true {
            finish(.swipe(movement.dx, width))
        } else {
            // A prior deletion can move this cell while the finger is held.
            let inside = initialBounds.contains(activeTouch.location(in: nil))
            let isTap = !leftTapSlop && inside && hypot(movement.dx, movement.dy) <= Self.touchSlop
            finish(isTap ? .tap : .cancelled)
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        finish(.cancelled)
    }

    override func reset() {
        releaseScrollPan()
        if activeTouch != nil {
            activeTouch = nil
            onFinish?(.cancelled)
        }
        isSwiping = false
        leftTapSlop = false
        arming = nil
        super.reset()
    }

    private func isArmed(horizontalTravel: CGFloat, timestamp: TimeInterval) -> Bool {
        arming?.update(horizontalTravel: horizontalTravel, rowWidth: view?.bounds.width ?? 0,
                       timestamp: timestamp) == true
    }

    private func displacement(_ touch: UITouch) -> CGVector {
        // Window coordinates keep scrolling from masking the distance the finger has travelled.
        let point = touch.location(in: nil)
        return CGVector(dx: point.x - origin.x, dy: point.y - origin.y)
    }

    private func finish(_ result: RowTouchResult) {
        #if DEBUG
        if let first = scrollPanSamples.first {
            let enabledCount = scrollPanSamples.filter { $0.enabled }.count
            let maxDrift = scrollPanSamples.map { abs($0.offset - first.offset) }.max() ?? 0
            onScrollPanTrace?(";scroll-pan=\(scrollPanSamples.count),\(enabledCount),\(maxDrift)")
        }
        #endif
        releaseScrollPan()
        if activeTouch != nil {
            activeTouch = nil
            onFinish?(result)
        }
        switch result {
        case .tap, .swipe: state = .recognized
        case .cancelled: state = .failed
        }
    }

    func releaseScrollPan() {
        #if DEBUG
        scrollPanSamples.removeAll()
        #endif
        let pan = pausedScrollPan
        pausedScrollPan = nil
        pan?.isEnabled = true
    }
}

/// One inbox row: senders, message count, date, avatar, subject and snippet, bold with a dot when unread. The avatar
/// is beside the sender and subject lines only, so the snippet keeps the row's full width.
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
                AvatarBesideLines {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(thread.senderNames.joined(separator: ", "))
                                .fontWeight(thread.isUnread ? .semibold : .regular)
                                .lineLimit(1)
                            if thread.messageCount > 1 {
                                Text("\(thread.messageCount)")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.4)
                            }
                            Spacer()
                            // One line at any text size: beside the avatar a large date would wrap and add height.
                            Text(MessageText.listDate(thread.lastMessageDate))
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.4)
                        }
                        Text(thread.subject.isEmpty ? "(no subject)" : thread.subject)
                            .font(.subheadline)
                            .fontWeight(thread.isUnread ? .semibold : .regular)
                            .lineLimit(1)
                    }
                    AvatarView(sender: thread.avatarSender, verdict: thread.avatarVerdict)
                }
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
