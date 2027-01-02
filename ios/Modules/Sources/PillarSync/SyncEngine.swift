import Foundation
import OSLog
import PillarStore

/// Brings the local store up to date with Gmail (FR-31, FR-32).
///
/// **The invariant.** Every thread the store shows in the inbox is whole and current: every message Gmail has in
/// it, with Gmail's labels, and a body for every message it shows (not trashed, spam or draft). Threads out of the
/// inbox carry no such promise. They may lack messages, bodies or changes, because nothing reads them until they come
/// back. "Current" means as of the history id the store holds. Every path keeps the promise:
/// - A thread enters the inbox only in the transaction that stores its fresh whole copy from `threads.get` (full
///   format), and only when that copy is in the inbox. The copy replaces the stored one and deletes stored messages
///   Gmail no longer has. That happens in a full sync for every listed thread. In an incremental sync it happens for
///   any message added, given `INBOX` or unhidden, in a thread the store doesn't show in the inbox. If the fresh copy
///   is out of the inbox again by then, it still replaces a stored copy, as metadata, and a 404 deletes it.
/// - A label change alone never brings a thread into the inbox. Only a change that adds `INBOX` or takes off a
///   hiding label can, and in a thread the store doesn't show in the inbox those parts are left out unless the
///   thread's fresh copy is in the same transaction. Only a whole fetch decides.
/// - A thread already in the inbox stays current through history. A message added or unhidden there is fetched, in
///   full when it is shown. Label changes and deletions are applied as recorded. A message history names without
///   its thread is looked up first, so it is planned by its thread like any other.
/// - After a 404 the history is gone, so a full sync re-fetches every listed thread whole. Before taking a stored
///   inbox thread the listing missed out of the inbox, it confirms with `threads.get`. Then it replays history from
///   the id taken before the listing, so changes made while it listed are applied. If there were any, it lists
///   again and fetches inbox threads the shifting listing skipped.
/// - Every write for a page, the replacements, deletions and new history id or full sync progress included, is one
///   `MailStore.apply(_:)` transaction. An interrupted incremental sync leaves the store as it was after some whole
///   page, at that page's history id. A full sync stores its history id only once its replay and relists are done.
///   Until then each page stores its progress instead (start history id, next page token, listed thread ids), and
///   the next sync continues that full sync from its next page. The end-of-listing reconcile counts every page the
///   full sync committed, in any run, and the replay from the start history id covers changes made between runs.
///
/// **What the inbox promise covers** (FR-34, PILLAR-D46 B, decision 0071). An inbox thread reads whole offline: its
/// messages' text, and each inline image its HTML shows of at most 5 MB (`InlineImageFetch.maxSize`), not its
/// attachments, which are fetched on a tap, nor a larger image, fetched when its message opens. The text is stored by
/// the sync itself. The images come after: once the sync has stored its mail and answered, a background fetch puts
/// each one not yet on disk into the attachment cache, through the cache the app opens messages with, so the
/// threads show before their images are in. A failed image doesn't fail the sync; the next sync tries it again.
public actor SyncEngine {
    public enum Outcome: Sendable, Equatable {
        case full
        case incremental
    }

    private typealias Waiter = CheckedContinuation<Outcome, any Error>

    /// The longest the queue waits before it tries an edit again, in seconds. The timer leaves a Gmail that refuses a sync
    /// alone for as long (`MailSyncTimer`).
    public static let longestRetryDelay: TimeInterval = 300

    private let client: GmailClient
    private let accountID: (@MainActor @Sendable () -> String?)?
    private let store: MailStore
    private let pageSize: Int
    private let fetchConcurrency: Int
    /// The ids of the labels the store holds, as the last `labels.list` left them. Nil until this engine has listed
    /// them, which makes its first incremental sync list them again.
    private var knownLabelIDs: Set<String>?
    /// Incremental syncs since the labels were last listed.
    private var syncsSinceLabels = 0
    /// Set when history names a label id the last listing lacked, or a best-effort listing fails. The incremental
    /// sync lists at its end, and only a successful listing clears it, so a failed one is tried again by the next.
    private var labelsOwed = false
    private let labelRefreshInterval: Int
    /// Callers the running pass will answer, and callers who asked while it ran, whom one more pass answers.
    private var currentWaiters: [Waiter] = []
    private var nextWaiters: [Waiter] = []
    private var worker: Task<Void, Never>?
    private var archiveWorker: Task<Void, Never>?
    private var archiveReplay: Task<Void, any Error>?
    private var archiveWake: Task<Void, Never>?
    private var outgoingReplay: Task<Void, Never>?
    private var outgoingReplayOwed = false
    private var outgoingWake: (date: Date, task: Task<Void, Never>)?
    private var snoozeWorker: Task<Void, Never>?
    private var snoozeWake: Task<Void, Never>?
    private var snoozeRestartRequested = false
    private var snoozeSchedulesOwed = false
    private let snoozeService: (any SnoozeService)?
    private var archiveAuthPaused = Set<String>()
    private let archiveNow: @Sendable () -> Date
    private var accountGeneration = 0
    private var immediateArchives: [(ids: Set<String>, accountID: String)] = []
    private var archiveReconciliation: Task<Void, Never>?
    private var syncMayWrite = false
    /// The send-as refresh the last sync started, which runs beside the sync's result rather than inside it.
    private var sendAsRefresh: (id: Int, task: Task<Void, Never>)?
    private var refreshCount = 0
    /// The pass that decodes stored mail again (decision 0064), which the last sync started, while it runs.
    private var redecode: (id: Int, task: Task<Void, Never>)?
    private var redecodeCount = 0
    #if DEBUG
    /// For tests: the last pass started, kept after it ends or `cancel()` drops it.
    private var lastRedecode: Task<Void, Never>?
    #endif
    private let redecodeBatchSize: Int
    /// Where the inline images of inbox mail go once fetched ahead (`InlineImageFetch`); nil fetches none.
    private let attachments: (any AttachmentCaching)?
    /// The fetch ahead of inline images the last sync started, while it runs.
    private var inlineImages: (id: Int, task: Task<Void, Never>)?
    private var inlineImagesCount = 0
    /// Set when a sync ends while a fetch ahead runs: that fetch runs once more when it ends, for what the sync stored.
    private var inlineImagesOwed = false
    #if DEBUG
    /// For tests: the last fetch ahead started, kept after it ends or `cancel()` drops it.
    private var lastInlineImages: Task<Void, Never>?
    /// For tests: told what each run of the fetch ahead did.
    private var onInlineImagesRun: (@Sendable (InlineImageFetch.Result) -> Void)?

    /// For tests, which build Debug: sets what `onInlineImagesRun` describes.
    func setObserver(inlineImagesRun: (@Sendable (InlineImageFetch.Result) -> Void)?) {
        onInlineImagesRun = inlineImagesRun
    }
    #endif
    /// The reading of older inbox mail's DMARC verdicts the last sync started, while it runs (`VerdictBackfill`).
    private var verdictBackfill: (id: Int, task: Task<Void, Never>)?
    private var verdictBackfillCount = 0
    /// Set when a sync ends while a backfill runs, which then runs once more: the sync shows Gmail can be reached
    /// again, and the run under way may be ending on the network's loss.
    private var verdictBackfillOwed = false
    private let onVerifiedMail: (@Sendable () -> Void)?
    #if DEBUG
    /// For tests: the last backfill started, kept after it ends or `cancel()` drops it.
    private var lastVerdictBackfill: Task<Void, Never>?
    #endif
    /// Bumped by `cancel()`, so a cancelled worker that is still unwinding leaves the next one's state alone.
    private var generation = 0
    /// For tests: told how many callers wait, for this pass and the next, each time one more asks. Nothing in the
    /// app sets it.
    private var onCallerWaiting: (@Sendable (Int) -> Void)?
    /// For tests: told each time a worker task ends, however it ends.
    private var onWorkerEnded: (@Sendable () -> Void)?

    #if DEBUG
    /// For tests, which build Debug: sets what `onCallerWaiting` and `onWorkerEnded` describe.
    func setObservers(callerWaiting: (@Sendable (Int) -> Void)? = nil, workerEnded: (@Sendable () -> Void)? = nil) {
        onCallerWaiting = callerWaiting
        onWorkerEnded = workerEnded
    }
    #endif

    /// - Parameters:
    ///   - pageSize: threads per `threads.list` page and records per `history.list` page; each page is one
    ///     store transaction.
    ///   - fetchConcurrency: how many thread or message fetches run at once.
    ///   - redecodeBatchSize: messages per batch of `redecodeStoredText`, each one store transaction.
    ///   - attachments: the cache the inline images of inbox mail are fetched into after each sync, the one the app
    ///     opens messages through; nil fetches none.
    ///   - labelRefreshInterval: an incremental sync lists the labels again every this many incremental syncs, and
    ///     on the first one this engine runs, so a renamed or deleted label shows within that bound. A label id the
    ///     last listing lacked, named in history, lists them at the end of that sync. A sync lists at most once,
    ///     with one `labels.list` call, always after its history replay (see `refreshLabels`).
    ///   - onVerifiedMail: told when the inbox may hold mail newly known to be verified (decision 0157): after each sync
    ///     that succeeds, after each page of older mail's verdicts, and once the account's own addresses are first
    ///     stored. The sync waits for it, so it returns at once.
    public init(
        client: GmailClient, store: MailStore, pageSize: Int = 100, fetchConcurrency: Int = 4,
        labelRefreshInterval: Int = 10, redecodeBatchSize: Int = 50, attachments: (any AttachmentCaching)? = nil,
        accountID: (@MainActor @Sendable () -> String?)? = nil,
        archiveNow: @escaping @Sendable () -> Date = { Date() }, snoozeService: (any SnoozeService)? = nil,
        onVerifiedMail: (@Sendable () -> Void)? = nil
    ) {
        self.onVerifiedMail = onVerifiedMail
        self.archiveNow = archiveNow
        self.snoozeService = snoozeService
        self.attachments = attachments
        self.redecodeBatchSize = max(1, redecodeBatchSize)
        self.labelRefreshInterval = max(1, labelRefreshInterval)
        self.client = client
        self.store = store
        self.accountID = accountID
        self.pageSize = pageSize
        self.fetchConcurrency = fetchConcurrency
    }

    /// Syncs, and says which kind of sync ran. Only one sync runs at a time. A call made while one runs is answered
    /// by one more sync that starts after it, which every such call shares, so no call is answered by a sync that
    /// began before it.
    @discardableResult
    public func sync() async throws -> Outcome {
        try await withCheckedThrowingContinuation { (waiter: Waiter) in
            if worker == nil {
                currentWaiters.append(waiter)
                let generation = generation
                worker = Task { await self.work(generation) }
            } else {
                nextWaiters.append(waiter)
            }
            onCallerWaiting?(currentWaiters.count + nextWaiters.count)
        }
    }

    /// Commits the local archive immediately and schedules its first delivery. A failed attempt stays queued.
    public func archive(threadID: String, accountID: String) async throws {
        try await queueMailboxEdit(accountID: accountID) {
            [try store.archive(threadID: threadID, accountID: accountID)].compactMap { $0 }
        }
    }

    public func trash(threadID: String, accountID: String, visibleMessageIDs: Set<String>? = nil) async throws {
        try await queueMailboxEdit(accountID: accountID) {
            [try store.trash(threadID: threadID, accountID: accountID, visibleMessageIDs: visibleMessageIDs)].compactMap { $0 }
        }
    }

    public func setLabel(threadID: String, accountID: String, labelID: String, add: Bool) async throws {
        try await queueMailboxEdit(accountID: accountID) {
            [try store.setLabel(threadID: threadID, accountID: accountID, labelID: labelID, add: add)].compactMap { $0 }
        }
    }

    /// Marks the messages the user has seen as read, in the store at once and in Gmail through the queue.
    public func markRead(threadID: String, accountID: String, messageIDs: Set<String>) async throws {
        try await queueMailboxEdit(accountID: accountID) {
            [try store.markRead(threadID: threadID, accountID: accountID, messageIDs: messageIDs)].compactMap { $0 }
        }
    }

    public func bulkEdit(threadIDs: Set<String>, accountID: String, edit: BulkMailboxEdit) async throws {
        try await queueMailboxEdit(accountID: accountID) {
            try store.queueBulkEdit(threadIDs: threadIDs, accountID: accountID, edit: edit)
        }
    }

    public func setSnooze(threadID: String, accountID: String, returnAt: Date?) async throws {
        guard snoozeService != nil else { throw CocoaError(.featureUnsupported) }
        try await queueMailboxEdit(accountID: accountID) {
            [try store.queueSnooze(threadID: threadID, accountID: accountID, returnAt: returnAt)].compactMap { $0 }
        }
    }

    private func startSnoozeDelivery() {
        guard let snoozeService else { return }
        if let snoozeWorker {
            if snoozeWorker.isCancelled { snoozeRestartRequested = true }
            return
        }
        snoozeWake?.cancel()
        snoozeWake = nil
        snoozeWorker = Task { await deliverSnoozes(using: snoozeService) }
    }

    private func deliverSnoozes(using service: any SnoozeService) async {
        defer {
            snoozeWorker = nil
            if snoozeRestartRequested {
                snoozeRestartRequested = false
                startSnoozeDelivery()
            }
        }
        guard let accountID = await accountID?(), !Task.isCancelled else { return }
        let log = Logger(subsystem: "dev.kylejs.pillar", category: "snooze")
        var deferredCancellations = Set<String>()
        do {
            while !Task.isCancelled {
                let intents = try store.snoozeServiceIntents(accountID: accountID).filter {
                    !deferredCancellations.contains($0.id)
                }
                let now = archiveNow()
                let next = intents.min { snoozeDeadline($0) < snoozeDeadline($1) }
                let deadline = next.map(snoozeDeadline)
                if snoozeSchedulesOwed, (deadline ?? .distantFuture) > now {
                    snoozeSchedulesOwed = false
                    do {
                        if let schedules = try await service.snoozeSchedules() {
                            try Task.checkCancellation()
                            try store.reconcileSnoozeSchedules(
                                accountID: accountID, returnTimes: schedules.returnTimes,
                                cancellingThreadIDs: schedules.cancellingThreadIDs)
                            let ids = schedules.returnTimes.keys.sorted()
                            let cached = Set(try store.threadRows(ids: ids).map(\.id))
                            let missing = ids.filter { !cached.contains($0) }
                            // If mail changed while Gmail answered, fetch again rather than publishing stale labels.
                            for _ in 0..<3 where !missing.isEmpty {
                                try Task.checkCancellation()
                                let mark = store.writeMark()
                                let threads = try await fetchThreads(missing, format: .full)
                                try Task.checkCancellation()
                                if try store.apply(replacing(threads), ifNothingWrittenSince: mark) { break }
                            }
                        }
                    } catch {
                        try Task.checkCancellation()
                        log.error("could not refresh the snooze schedule list")
                    }
                    continue
                }
                guard let next, let deadline else { return }
                if deadline > now {
                    snoozeWake = Task {
                        do {
                            try await Task.sleep(for: .seconds(deadline.timeIntervalSince(now)))
                            startSnoozeDelivery()
                        } catch {}
                    }
                    return
                }
                do {
                    if next.refreshOwed {
                        try await refreshReturnedSnooze(next, accountID: accountID)
                    } else if next.serviceDelivered, let returnAt = next.returnAt, now < returnAt {
                        try await refreshAppliedSnooze(next, accountID: accountID, returnAt: returnAt, using: service)
                    } else if next.serviceDelivered {
                        let cancelling = next.returnAt == nil
                        let pending = try await service.hasPendingSnoozeWork(threadID: next.threadID, cancelling: cancelling)
                        try Task.checkCancellation()
                        guard let pending else {
                            // Older servers cannot confirm settlement. Retry at the next sync, without a timer.
                            deferredCancellations.insert(next.id)
                            continue
                        }
                        if pending {
                            let delay: TimeInterval = cancelling ? 5 : 30
                            try store.recordSnoozeServiceRetry(next, accountID: accountID,
                                                               retryAt: archiveNow().addingTimeInterval(delay))
                        } else {
                            try store.recordSnoozeServiceDelivery(next, accountID: accountID, refreshOwed: true)
                        }
                    } else {
                        try await service.deliverSnooze(threadID: next.threadID, returnAt: next.returnAt)
                        try Task.checkCancellation()
                        try store.recordSnoozeServiceDelivery(next, accountID: accountID, refreshOwed: false)
                    }
                } catch {
                    try Task.checkCancellation()
                    let delay = min(Self.longestRetryDelay, 5 * pow(2, Double(min(next.attempts, 6))))
                    try store.recordSnoozeServiceRetry(next, accountID: accountID,
                                                       retryAt: archiveNow().addingTimeInterval(delay))
                    log.error("snooze delivery or Gmail refresh remains queued")
                }
            }
        } catch is CancellationError {
            return
        } catch {
            log.error("could not update the snooze service queue")
        }
    }

    private func refreshAppliedSnooze(
        _ intent: SnoozeIntent, accountID: String, returnAt: Date, using service: any SnoozeService
    ) async throws {
        let applied = try await service.hasAppliedSnooze(threadID: intent.threadID, returnAt: returnAt)
        try Task.checkCancellation()
        if applied == true {
            let mark = store.writeMark()
            let threads = try await fetchThreads([intent.threadID], format: .full)
            try Task.checkCancellation()
            if canReconcileSnooze, try store.reconcileArchive(
                id: intent.id, accountID: accountID, with: replacing(threads), ifNothingWrittenSince: mark
            ) {
                try resumeTriageAfterSnooze(threadID: intent.threadID, accountID: accountID)
                reconcileDeliveredArchives()
                return
            }
        }
        // An older service can only confirm when the schedule has left its list after the return.
        let retryAt = applied == nil ? returnAt : min(returnAt, archiveNow().addingTimeInterval(5))
        try store.recordSnoozeServiceRetry(intent, accountID: accountID, retryAt: retryAt)
    }

    /// A write in flight must record its result before we can requeue any edits the scheduler may have overwritten.
    private var canReconcileSnooze: Bool {
        !syncMayWrite && archiveWorker == nil && archiveReplay == nil
    }

    private func refreshReturnedSnooze(_ intent: SnoozeIntent, accountID: String) async throws {
        let mark = store.writeMark()
        let threads = try await fetchThreads([intent.threadID], format: .full)
        try Task.checkCancellation()
        if canReconcileSnooze, try store.reconcileSnoozeReturn(
            intent, accountID: accountID, with: replacing(threads), ifNothingWrittenSince: mark
        ) {
            try resumeTriageAfterSnooze(threadID: intent.threadID, accountID: accountID)
            reconcileDeliveredArchives()
            return
        }
        // The read raced another writer. Keep the refresh owed and take a fresh snapshot.
        try store.recordSnoozeServiceRetry(intent, accountID: accountID,
                                           retryAt: archiveNow().addingTimeInterval(5))
    }

    private func resumeTriageAfterSnooze(threadID: String, accountID: String) throws {
        let pending = try store.pendingArchives(accountID: accountID).filter { $0.threadID == threadID }
        immediateArchives.append(contentsOf: pending.map { (ids: Set([$0.id]), accountID: accountID) })
        startImmediateArchives()
    }

    #if DEBUG
    func waitForSnoozeDelivery() async {
        await snoozeWorker?.value
    }
    #endif

    private func snoozeDeadline(_ intent: SnoozeIntent) -> Date {
        let retryAt = intent.retryAt ?? .distantPast
        if intent.serviceDelivered, !intent.refreshOwed, !intent.needsScheduleRefresh, let returnAt = intent.returnAt {
            return max(retryAt, returnAt)
        }
        return retryAt
    }

    private func queueMailboxEdit(accountID: String, _ enqueue: () throws -> [String]) async throws {
        let generation = accountGeneration
        if let currentAccount = self.accountID {
            guard await currentAccount() == accountID else { throw CancellationError() }
        }
        try Task.checkCancellation()
        guard generation == accountGeneration else { throw CancellationError() }
        let ids = try enqueue()
        guard !ids.isEmpty else { return }
        immediateArchives.append((Set(ids), accountID))
        startImmediateArchives()
    }

    private func startImmediateArchives() {
        guard archiveWorker == nil, archiveReplay == nil, !immediateArchives.isEmpty else { return }
        archiveWorker = Task { await deliverNewArchives() }
    }

    private func deliverNewArchives() async {
        defer {
            archiveWorker = nil
            startImmediateArchives()
        }
        while !Task.isCancelled, archiveReplay == nil, !immediateArchives.isEmpty {
            let (ids, account) = immediateArchives.removeFirst()
            do {
                guard !archiveAuthPaused.contains(account) else { continue }
                let pending = try store.pendingArchives(accountID: account)
                // Leave a thread's later intent queued if its first pending edit needs replay.
                var seen = Set<String>()
                let ready = pending.filter { seen.insert($0.threadID).inserted && ids.contains($0.id) }
                guard !ready.isEmpty else { continue }
                try await deliverArchives(ready, accountID: account)
            } catch {
                if !Task.isCancelled {
                    Logger(subsystem: "dev.kylejs.pillar", category: "sync").error("archive delivery remains queued")
                }
            }
        }
    }

    /// Give each sync pass one finite snapshot of this account's durable queue. New archives can still update the
    /// store during replay and get their immediate attempt once this snapshot releases the mutation lane.
    private func replayArchives() async throws {
        guard let accountID else { return }
        let accountGeneration = self.accountGeneration
        // Account recovery can make Gmail usable after this lookup. Let the next pass replay before reading mail.
        let account = await accountID()
        try Task.checkCancellation()
        guard let account else { throw AccessTokenError.refreshUnavailable }
        if let previous = archiveReplay {
            _ = await previous.result
            try Task.checkCancellation()
        }
        guard accountGeneration == self.accountGeneration else { throw CancellationError() }
        archiveWake?.cancel()
        archiveWake = nil
        let immediate = archiveWorker
        let replay = Task {
            defer {
                archiveReplay = nil
                // A cancelled sync may have replaced the wake before it reached delivery's scheduling step.
                if Task.isCancelled, accountGeneration == self.accountGeneration {
                    do {
                        try scheduleArchiveWake(accountID: account, includingReady: true)
                    } catch {
                        Logger(subsystem: "dev.kylejs.pillar", category: "sync").error("could not reschedule archive replay")
                    }
                }
                startImmediateArchives()
            }
            await immediate?.value
            try Task.checkCancellation()
            // An explicit sync after sign-in may resume immediately. Stop again on an auth refusal.
            archiveAuthPaused.remove(account)
            try await deliverArchives(store.pendingArchives(accountID: account), accountID: account)
        }
        archiveReplay = replay
        try await replay.value
        try Task.checkCancellation()
    }

    /// Coalesces compatible rows in order, leaving later intents behind a blocked row on the same thread.
    private func deliverArchives(_ archives: [QueuedArchive], accountID: String) async throws {
        var groups: [[QueuedArchive]] = []
        var messageIDs = Set<String>()
        var blocked = Set<String>()
        for archive in archives {
            guard !blocked.contains(archive.threadID) else { continue }
            if archive.isParked || archive.retryAt.map({ $0 > archiveNow() }) == true {
                blocked.insert(archive.threadID)
                continue
            }
            let combined = messageIDs.union(archive.messageIDs)
            if let first = groups.last?.first,
               !first.isSnooze, !archive.isSnooze,
               first.labelID != Label.trashID || first.bulkActionID != nil,
               first.labelID == archive.labelID, first.addsLabel == archive.addsLabel,
               first.bulkActionID == archive.bulkActionID, combined.count <= 1_000 {
                groups[groups.count - 1].append(archive)
                messageIDs = combined
            } else {
                groups.append([archive])
                messageIDs = Set(archive.messageIDs)
            }
        }

        var failedThreads = Set<String>()
        for group in groups {
            let ids = group.filter { !failedThreads.contains($0.threadID) }.map(\.id)
            try Task.checkCancellation()
            let ready = try store.claimArchives(ids: ids, accountID: accountID)
            guard !ready.isEmpty else { continue }
            do {
                try await sendArchives(ready, accountID: accountID)
            } catch {
                try Task.checkCancellation()
                let pending: [QueuedArchive]
                if ready.first?.labelID == Label.trashID, ready.first?.bulkActionID != nil {
                    // Bulk Trash may have settled one partition before the other failed.
                    let pendingIDs = Set(try store.pendingArchives(accountID: accountID).map(\.id))
                    pending = ready.filter { pendingIDs.contains($0.id) }
                } else {
                    pending = ready
                }
                if pending.count > 1, error is GmailError, case .permanent = archiveDisposition(error) {
                    // A refusal names no member of batchModify. Isolate the failing row before parking anything.
                    for archive in pending where !failedThreads.contains(archive.threadID) {
                        if try await sendOneArchive(archive, accountID: accountID) {
                            failedThreads.insert(archive.threadID)
                        }
                    }
                } else if pending.count == 1, error as? GmailError == .notFound, let archive = pending.first,
                          archive.labelID == Label.inboxID, !archive.addsLabel {
                    if try await resolveGoneArchive(archive, accountID: accountID) {
                        failedThreads.insert(archive.threadID)
                    }
                } else {
                    try recordArchiveFailure(error, archives: pending, accountID: accountID)
                    failedThreads.formUnion(pending.map(\.threadID))
                }
            }
        }
        try scheduleArchiveWake(accountID: accountID)
    }

    private func sendArchives(_ archives: [QueuedArchive], accountID: String) async throws {
        try Task.checkCancellation()
        guard let first = archives.first else { return }
        if first.labelID == Label.trashID, first.bulkActionID != nil {
            try await deliverBatchTrash(archives, accountID: accountID)
            return
        }
        let snoozedLabel: Label?
        if first.isSnooze {
            snoozedLabel = try await client.setSnoozed(threadID: first.threadID, snoozed: !first.addsLabel)
        } else {
            snoozedLabel = nil
            if first.labelID == Label.trashID {
                try await deliverTrash(first)
            } else {
                try await deliverLabelEdits(archives, labelID: first.labelID, add: first.addsLabel)
            }
        }
        try markDelivered(archives, accountID: accountID, snoozedLabel: snoozedLabel)
        if first.isSnooze { startSnoozeDelivery() }
    }

    /// Returns true when the failed intent still blocks later actions on its thread.
    private func sendOneArchive(_ archive: QueuedArchive, accountID: String) async throws -> Bool {
        do {
            try await sendArchives([archive], accountID: accountID)
            return false
        } catch GmailError.notFound where archive.labelID == Label.inboxID && !archive.addsLabel {
            return try await resolveGoneArchive(archive, accountID: accountID)
        } catch {
            try recordArchiveFailure(error, archives: [archive], accountID: accountID)
            return true
        }
    }

    private func resolveGoneArchive(_ archive: QueuedArchive, accountID: String) async throws -> Bool {
        do {
            var targets = archive.messageIDs
            while true {
                let threads = try await fetchThreads([archive.threadID], format: .metadata)
                try Task.checkCancellation()
                let live = Set(threads.compactMap(\.1).flatMap { ($0.messages ?? []).map(\.id) })
                let remaining = targets.filter { live.contains($0) }
                if remaining.isEmpty {
                    try store.retireArchive(id: archive.id, accountID: accountID)
                    break
                }
                // Each retry must lose a target. Newer mail was never part of this intent.
                guard remaining.count < targets.count else { throw GmailError.notFound }
                targets = remaining
                do {
                    try await client.batchModify(messageIDs: targets, addLabelIDs: [], removeLabelIDs: [Label.inboxID])
                } catch GmailError.notFound {
                    continue
                }
                try Task.checkCancellation()
                try store.markArchivesDelivered(ids: [archive.id], accountID: accountID)
                break
            }
            reconcileDeliveredArchives()
            return false
        } catch {
            try recordArchiveFailure(error, archives: [archive], accountID: accountID)
            return true
        }
    }

    private enum ArchiveDisposition { case retry, pause, permanent }

    private func archiveDisposition(_ error: any Error) -> ArchiveDisposition {
        switch error {
        case GmailError.needsSignIn, AccessTokenError.needsSignIn, AccessTokenError.missingGmailAccess:
            .pause
        case GmailError.http(_, let reason) where reason?.kind == .missingScope:
            .pause
        case is URLError, AccessTokenError.refreshUnavailable, GmailError.invalidResponse:
            .retry
        case GmailError.http(let status, let reason)
            where status == 429 || (500..<600).contains(status) || reason?.kind == .rateLimited:
            .retry
        default:
            .permanent
        }
    }

    private func recordArchiveFailure(
        _ error: any Error, archives: [QueuedArchive], accountID: String
    ) throws {
        try Task.checkCancellation()
        if error is CancellationError { throw error }
        switch archiveDisposition(error) {
        case .pause:
            archiveAuthPaused.insert(accountID)
            archiveWake?.cancel()
            archiveWake = nil
            throw error
        case .retry:
            let now = archiveNow()
            for archive in archives {
                let delay = min(Self.longestRetryDelay, 5 * pow(2, Double(min(archive.attempts, 6))))
                try store.recordArchiveFailure(ids: [archive.id], accountID: accountID,
                                               retryAt: now.addingTimeInterval(delay))
            }
        case .permanent:
            // An unclassified storage or programming error must not park an otherwise valid intent.
            guard error is GmailError else { throw error }
            try store.recordArchiveFailure(ids: archives.map(\.id), accountID: accountID, retryAt: nil)
        }
    }

    private func scheduleArchiveWake(accountID: String, includingReady: Bool = false) throws {
        guard self.accountID != nil, !archiveAuthPaused.contains(accountID) else { return }
        var seen = Set<String>()
        let next = try store.pendingArchives(accountID: accountID)
            .filter { seen.insert($0.threadID).inserted && !$0.isParked }
            .compactMap { $0.retryAt ?? (includingReady ? archiveNow() : nil) }.min()
        archiveWake?.cancel()
        guard let next else {
            archiveWake = nil
            return
        }
        let delay = max(0, next.timeIntervalSince(archiveNow()))
        archiveWake = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(delay))
                try Task.checkCancellation()
                await self?.wakeArchiveReplay()
            } catch {
                // Account changes and new replay passes cancel the old wake.
            }
        }
    }

    private func wakeArchiveReplay() async {
        archiveWake = nil
        guard archiveReplay == nil else { return }
        do {
            try await replayArchives()
        } catch is CancellationError {
            return
        } catch {
            Logger(subsystem: "dev.kylejs.pillar", category: "sync").error("scheduled archive replay paused")
        }
    }

    private func markDelivered(_ edits: [QueuedArchive], accountID: String, snoozedLabel: Label? = nil) throws {
        try Task.checkCancellation()
        try store.markArchivesDelivered(ids: edits.map(\.id), accountID: accountID, snoozedLabel: snoozedLabel)
        reconcileDeliveredArchives()
    }

    private func deliverLabelEdits(_ edits: [QueuedArchive], labelID: String, add: Bool) async throws {
        let added = add ? [labelID] : []
        let removed = add ? [] : [labelID]
        do {
            try await client.batchModify(messageIDs: edits.flatMap(\.messageIDs), addLabelIDs: added, removeLabelIDs: removed)
        } catch let error as GmailError {
            if !Label.isSystemID(labelID), error.status == 400 || error == .notFound,
               !(try await client.labels()).contains(where: { $0.id == labelID }) {
                try Task.checkCancellation()
                // Settle the overlay through a fresh thread read and refresh the catalog after history.
                labelsOwed = true
                return
            }
            guard error == .notFound, labelID != Label.inboxID || add else { throw error }
            // A removed message can make the batch fail. Check each target thread and apply to the survivors.
            for edit in edits {
                let threads = try await fetchThreads([edit.threadID], format: .metadata)
                let existing = Set(threads.first?.1?.messages?.map(\.id) ?? [])
                try await client.batchModify(messageIDs: edit.messageIDs.filter { existing.contains($0) },
                                             addLabelIDs: added, removeLabelIDs: removed)
            }
        }
    }

    private func deliverBatchTrash(
        _ edits: [QueuedArchive], accountID: String, missingFrom: Set<String>? = nil, archiveOnly: Bool = false
    ) async throws {
        let threads = try await fetchThreads(edits.map(\.threadID), format: .metadata)
        try Task.checkCancellation()
        let messagesByThread = Dictionary(uniqueKeysWithValues: threads)
        var trash: [QueuedArchive] = []
        var trashIDs: [String] = []
        var archive: [QueuedArchive] = []
        var archiveIDs: [String] = []
        for edit in edits {
            let messages = (messagesByThread[edit.threadID] ?? nil)?.messages ?? []
            let targets = trashTargets(edit, messages: messages)
            if archiveOnly || targets.hasNewerReply {
                archive.append(edit)
                archiveIDs += targets.ids
            } else {
                trash.append(edit)
                trashIDs += targets.ids
            }
        }
        if let missingFrom, missingFrom.isSubset(of: Set(trashIDs + archiveIDs)) {
            // A refusal without a disappeared target must follow the ordinary failure policy.
            throw GmailError.notFound
        }
        for (receipts, ids, addsTrash) in [(trash, trashIDs, true), (archive, archiveIDs, false)] where !receipts.isEmpty {
            do {
                try await client.batchModify(messageIDs: ids, addLabelIDs: addsTrash ? [Label.trashID] : [],
                                             removeLabelIDs: [Label.inboxID])
                try markDelivered(receipts, accountID: accountID)
            } catch GmailError.notFound {
                // Retry only this partition. A fresh read can also reveal a newer reply.
                try await deliverBatchTrash(receipts, accountID: accountID, missingFrom: Set(ids), archiveOnly: !addsTrash)
            }
        }
    }

    private func deliverTrash(_ edit: QueuedArchive) async throws {
        let threads = try await fetchThreads([edit.threadID], format: .metadata)
        let targets = trashTargets(edit, messages: threads.first?.1?.messages ?? [])
        if targets.hasNewerReply {
            try await client.batchModify(messageIDs: targets.ids, addLabelIDs: [], removeLabelIDs: [Label.inboxID])
        } else {
            for id in targets.ids {
                try Task.checkCancellation()
                do {
                    try await client.trash(messageID: id)
                } catch GmailError.notFound {
                    // It disappeared between the thread read and the trash request.
                    continue
                }
            }
        }
    }

    private func trashTargets(_ edit: QueuedArchive, messages: [GmailMessage]) -> (ids: [String], hasNewerReply: Bool) {
        let targets = Set(edit.messageIDs)
        let visible = messages.filter { !$0.isHidden }
        let ids = visible.map(\.id).filter { targets.contains($0) }
        // Archive the original targets if a newer reply appeared. A restored older message
        // does not change the action. Either mutation leaves all nontargets alone.
        let hasNewerReply = visible.contains { message in
            guard !targets.contains(message.id) else { return false }
            // An older queued edit or a response without a date cannot rule out a newer reply.
            guard let snapshotDate = edit.trashSnapshotDate,
                  let date = message.arrivalMilliseconds else { return true }
            return date > snapshotDate
        }
        return (ids, hasNewerReply)
    }

    private func reconcileDeliveredArchives() {
        guard archiveReconciliation == nil, !syncMayWrite else { return }
        archiveReconciliation = Task { await finishDeliveredArchives() }
    }

    private func finishDeliveredArchives() async {
        defer { if !Task.isCancelled { archiveReconciliation = nil } }
        let log = Logger(subsystem: "dev.kylejs.pillar", category: "sync")
        let activeAccount: String?
        if let accountID {
            guard let account = await accountID() else { return }
            activeAccount = account
        } else {
            activeAccount = nil
        }
        var attempted = Set<String>()
        while !Task.isCancelled, !syncMayWrite {
            let archives: [(id: String, accountID: String, threadID: String)]
            do {
                archives = try store.archivesAwaitingReconciliation().filter {
                    (activeAccount == nil || $0.accountID == activeAccount) && !attempted.contains($0.id)
                }
            } catch {
                log.error("could not read delivered archives")
                return
            }
            guard !archives.isEmpty else { return }
            for archive in archives {
                attempted.insert(archive.id)
                do {
                    for _ in 0..<3 {
                        try Task.checkCancellation()
                        let mark = store.writeMark()
                        let threads = try await fetchThreads([archive.threadID], format: .full)
                        try Task.checkCancellation()
                        // A pass started during the fetch can still publish an older snapshot.
                        guard !syncMayWrite else { return }
                        if try store.reconcileArchive(id: archive.id, accountID: archive.accountID,
                                                      with: replacing(threads), ifNothingWrittenSince: mark) {
                            break
                        }
                    }
                } catch is CancellationError {
                    return
                } catch {
                    log.error("archive verification remains pending")
                }
            }
        }
    }

    #if DEBUG
    func waitForArchiveDelivery() async {
        _ = await archiveReplay?.result
        await archiveWorker?.value
        await archiveReconciliation?.value
    }
    #endif

    /// Called after an outgoing queue write commits. A wake during replay asks for one more pass.
    func outgoingQueued(at date: Date, session: Int, accountGeneration: Int? = nil) {
        guard accountGeneration == nil || accountGeneration == self.accountGeneration,
              store.outgoingSessionMark() == session else { return }
        if let wake = outgoingWake, wake.date <= date { return }
        outgoingWake?.task.cancel()
        let delay = max(0, date.timeIntervalSinceNow)
        outgoingWake = (date, Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(delay))
                await self?.wakeOutgoingReplay(at: date, session: session)
            } catch {
                // An earlier deadline or account teardown replaced this wake.
            }
        })
    }

    private func wakeOutgoingReplay(at date: Date, session: Int) async {
        guard !Task.isCancelled, outgoingWake?.date == date else { return }
        outgoingWake = nil
        guard store.outgoingSessionMark() == session else { return }
        requestOutgoingReplay()
    }

    private func requestOutgoingReplay() {
        guard outgoingReplay == nil else {
            outgoingReplayOwed = true
            return
        }
        let accountGeneration = accountGeneration
        let sender = GmailMailSender(client: client, store: store, wakeReplay: { [weak self] date, session in
            await self?.outgoingQueued(at: date, session: session, accountGeneration: accountGeneration)
        })
        outgoingReplay = Task {
            await sender.replay()
            outgoingReplay = nil
            if outgoingReplayOwed {
                outgoingReplayOwed = false
                requestOutgoingReplay()
            }
        }
    }

    #if DEBUG
    func waitForOutgoingReplay() async {
        while let outgoingReplay { await outgoingReplay.value }
    }
    #endif

    /// Stops work for account teardown, leaving unacknowledged archives in the store until it is erased.
    public func cancel() {
        accountGeneration += 1
        outgoingReplayOwed = false
        // Keep the worker registered while it settles its claim.
        outgoingReplay?.cancel()
        outgoingWake?.task.cancel()
        outgoingWake = nil
        archiveWake?.cancel()
        archiveWake = nil
        snoozeWake?.cancel()
        snoozeWake = nil
        snoozeRestartRequested = false
        snoozeSchedulesOwed = false
        snoozeWorker?.cancel()
        archiveAuthPaused.removeAll()
        archiveReplay?.cancel()
        archiveWorker?.cancel()
        immediateArchives.removeAll()
        archiveReconciliation?.cancel()
        archiveReconciliation = nil
        cancelSync(reconcileArchives: false)
    }

    /// Stops the running sync before its next store write, and fails every call waiting on it with
    /// `CancellationError`. The store keeps the pages already applied, with the history id or full sync progress
    /// they stored. A `sync()` made after this starts a new pass, which continues from what the store holds. It also
    /// stops the pass that decodes stored mail again, which keeps the batches it stored (decision 0064), and the fetch
    /// ahead of inline images, which starts no more fetches (decision 0071), and the verdict backfill, which stores nothing more (decision
    /// 0132). Outgoing replay has its own lifetime.
    public func cancelSync() {
        cancelSync(reconcileArchives: true)
    }

    private func cancelSync(reconcileArchives: Bool) {
        sendAsRefresh?.task.cancel()
        redecode?.task.cancel()
        redecode = nil
        inlineImages?.task.cancel()
        inlineImages = nil
        inlineImagesOwed = false
        verdictBackfill?.task.cancel()
        verdictBackfill = nil
        verdictBackfillOwed = false
        guard let worker else { return }
        worker.cancel()
        archiveReplay?.cancel()
        self.worker = nil
        generation += 1
        syncMayWrite = false
        if reconcileArchives { reconcileDeliveredArchives() }
        let waiters = currentWaiters + nextWaiters
        currentWaiters = []
        nextWaiters = []
        for waiter in waiters { waiter.resume(throwing: CancellationError()) }
    }

    private func work(_ generation: Int) async {
        defer { onWorkerEnded?() }
        while self.generation == generation, !currentWaiters.isEmpty {
            startSnoozeDelivery()
            let result: Result<Outcome, any Error>
            requestOutgoingReplay()
            do {
                try await replayArchives()
                try Task.checkCancellation()
                syncMayWrite = true
                result = .success(try await run())
            } catch {
                result = .failure(error)
            }
            // cancel() has already answered this pass's callers, and a newer worker may own the state.
            guard self.generation == generation else { return }
            // This pass may have suppressed either stale labels or a real move back to Inbox.
            syncMayWrite = false
            reconcileDeliveredArchives()
            snoozeSchedulesOwed = true
            startSnoozeDelivery()
            for waiter in currentWaiters { waiter.resume(with: result) }
            currentWaiters = nextWaiters
            nextWaiters = []
        }
        if self.generation == generation { worker = nil }
    }

    private func run() async throws -> Outcome {
        // An unfinished full sync is finished before anything else. This engine starts a full sync only when the
        // store has no history id or Gmail answered 404 to it, so a history id stored beside the progress is one
        // Gmail has already refused.
        if let progress = try store.fullSyncProgress() {
            try await fullSync(resuming: progress)
            startSendAsRefresh()
            startRedecode()
            startInlineImageFetch()
            startVerdictBackfill()
            return .full
        }
        if let historyID = try store.historyID() {
            do {
                // A rename keeps its id and shows in no history record, and a deletion may show in none, so
                // labels are also listed on a schedule counted in syncs. The listing comes after the replay, so
                // nothing the replay applies can put back a label the listing found deleted.
                syncsSinceLabels += 1
                try await incrementalSync(from: historyID)
                if knownLabelIDs == nil || labelsOwed || syncsSinceLabels >= labelRefreshInterval { try await refreshLabels(bestEffort: true) }
                startSendAsRefresh()
                startRedecode()
                startInlineImageFetch()
                startVerdictBackfill()
                return .incremental
            } catch GmailError.notFound {
                // FR-32: Gmail no longer has history from this id. Only history.list throws notFound here:
                // a message or thread that is gone is skipped where it is fetched.
            }
        }
        try await fullSync(resuming: nil)
        startSendAsRefresh()
        startRedecode()
        startInlineImageFetch()
        startVerdictBackfill()
        return .full
    }

    /// FR-21: starts listing the account's send-as addresses and replacing the stored ones, off the sync's own
    /// path: the sync's result doesn't wait for it, because the client retries a 429 or 5xx for up to two minutes
    /// and a silent push has 25 seconds. A refresh still running from an earlier sync is cancelled and replaced.
    /// It never fails the sync: a failed call (a 403, no network, a body that doesn't decode) is logged and leaves
    /// the stored addresses as they were. `cancel()` stops it, and then it writes nothing.
    private func startSendAsRefresh() {
        sendAsRefresh?.task.cancel()
        refreshCount += 1
        let id = refreshCount
        let task = Task { await self.refreshSendAs(id) }
        sendAsRefresh = (id, task)
    }

    private func refreshSendAs(_ id: Int) async {
        defer { if sendAsRefresh?.id == id { sendAsRefresh = nil } }
        let addresses: [SendAsAddress]
        do {
            addresses = try await client.sendAs().map(\.storeAddress)
            try Task.checkCancellation()
        } catch {
            Logger(subsystem: "pillar.sync", category: "sendAs").error("Send-as listing failed; keeping the stored addresses")
            return
        }
        // No suspension from the cancellation check to the write, so a cancel() that follows can't be overtaken.
        do {
            let isFirst = try store.sendableAddresses().isEmpty
            try store.replaceSendAs(addresses)
            // The sync's own call found no sender while there were none (`MailStore.verifiedInboxSenders`).
            if isFirst { onVerifiedMail?() }
        } catch {
            Logger(subsystem: "pillar.sync", category: "sendAs").error("Storing the send-as addresses failed")
        }
    }

    #if DEBUG
    /// For tests, which build Debug: returns once the send-as refresh a sync started has ended.
    func sendAsRefreshEnded() async {
        await sendAsRefresh?.task.value
    }
    #endif

    // MARK: Full sync

    /// Lists the inbox page by page, fetching each listed thread whole, then replays history from the id taken
    /// before the listing. Each page's transaction stores the progress: the start history id, the next page
    /// token and the ids listed on that page. Given stored progress, it continues from there with the stored
    /// start history id, unless Gmail no longer has history from that id or refuses the stored page token: then
    /// it drops the progress and starts over.
    private func fullSync(resuming stored: FullSyncProgress?) async throws {
        let client = client
        var resumed: FullSyncProgress?
        if let stored {
            // A full sync whose start history id has expired can't replay the changes made since its pages were
            // listed, so it would end with no history id and run again in full. Checked up front, with one record.
            if try await historyIsAvailable(from: stored.startHistoryID) {
                resumed = stored
            } else {
                try apply(SyncBatch(fullSync: .cleared))
            }
        }
        // Taken before the listing. History from here is replayed at the end.
        let startHistoryID: String
        if let resumed {
            startHistoryID = resumed.startHistoryID
        } else {
            startHistoryID = try await client.profile().historyId
        }

        var pageToken = resumed?.pageToken
        // A resumed full sync whose stored token is nil had listed its last page: only the replay is owed.
        var listingDone = resumed != nil && pageToken == nil
        var usingStoredToken = pageToken != nil
        while !listingDone {
            let page: GmailThreadList
            do {
                page = try await client.inboxThreads(pageToken: pageToken, maxResults: pageSize)
            } catch let error as GmailError where usingStoredToken && (error.status == 400 || error == .notFound) {
                // Gmail's reference doesn't say what threads.list answers to a page token it no longer accepts.
                // A 400 or 404 to the first call made with the stored token is taken as that, and the full sync
                // starts over. Calls with tokens from this run pass errors on as usual.
                try apply(SyncBatch(fullSync: .cleared))
                try await fullSync(resuming: nil)
                return
            }
            usingStoredToken = false
            let threadIDs = page.threads?.map(\.id) ?? []
            let threads = try await fetchThreads(threadIDs, format: .full)
            pageToken = page.nextPageToken

            var batch = try replacing(threads)
            if pageToken == nil {
                // The listing is complete only now. A stored inbox thread it didn't return, on this page or on a
                // page committed earlier by this full sync (in this run or an interrupted one), is confirmed with
                // Gmail: listings page while mail moves, so a thread still in the inbox can be skipped.
                let missed = try store.unlistedInboxThreadIDs().subtracting(threadIDs)
                let confirmed = try await fetchThreads(Array(missed).sorted(), format: .metadata)
                let stillInInbox = confirmed.filter { $0.1?.isInInbox == true }.map(\.0)
                let refreshed = try await fetchThreads(stillInInbox, format: .full)
                let others = confirmed.filter { $0.1?.isInInbox != true }
                // Out of the inbox now: its labels and messages as Gmail has them, with no new bodies.
                batch.merge(try replacing(refreshed + others, bodies: { thread in stillInInbox.contains(thread.id) }))
            }
            // The progress, not a history id: until the replay below is done, the listing may have skipped a
            // thread, so an interrupted full sync continues as a full sync rather than as an incremental one.
            batch.fullSync = .listed(
                FullSyncProgress(startHistoryID: startHistoryID, pageToken: pageToken), threadIDs: threadIDs)
            try apply(batch)
            listingDone = pageToken == nil
        }

        // Changes made while the listing ran, in this run or since an interrupted one. If there were any, the
        // listing may have shifted between pages and skipped a thread that was in the inbox all along, so list
        // again (ids only) and fetch any the store lacks. Bounded, since mail can keep arriving. A thread still
        // skipped after that arrives only when a message is added to it or a message in it is moved to the inbox.
        var replayed = try await replay(from: startHistoryID)
        var relists = 0
        while replayed.changed, relists < 3, let historyID = replayed.historyID {
            relists += 1
            let listed = try await listInbox()
            let inInbox = try store.inboxThreadIDs()
            let missing = listed.filter { !inInbox.contains($0) }
            let threads = try await fetchThreads(missing, format: .full)
            try apply(try replacing(threads.filter { $0.1?.isInInbox == true }))
            replayed = try await replay(from: historyID)
        }
        // The labels are listed after the last replay, as an incremental sync lists them (see `refreshLabels`). A
        // full sync needs the list, so a failed listing fails it, and the next sync owes only the replay and this.
        try await refreshLabels()
        // Only now is the full sync done: its progress goes, in the transaction that stores its history id. If
        // Gmail dropped the history before the replay ran, no id is stored, and the next sync runs a new full sync
        // from the start.
        try apply(SyncBatch(historyID: replayed.historyID, fullSync: .cleared))
    }

    /// Whether `history.list` still answers from `historyID`, asked for one record.
    private func historyIsAvailable(from historyID: String) async throws -> Bool {
        do {
            _ = try await client.history(startHistoryID: historyID, pageToken: nil, maxResults: 1)
            return true
        } catch GmailError.notFound {
            return false
        }
    }

    /// Replaces the stored labels with Gmail's current list, which takes every user label id the list lacks off the
    /// stored messages (`MailStore.replaceLabels`). A sync calls it only after its history replay: records older than
    /// the listing can name a label deleted since (added to a message, then deleted), and applied after the listing
    /// they would put it back with nothing to take it off. With `bestEffort`, a failed listing (not a cancellation)
    /// is logged and skipped, wiping nothing, and the labels stay owed, so the next incremental sync lists: a refresh
    /// is an extra, and mustn't hold up the history. A full sync needs the list, so it lets the error through.
    private func refreshLabels(bestEffort: Bool = false) async throws {
        let labels: [Label]
        do {
            labels = try await client.labels().map(\.storeLabel)
        } catch where bestEffort && !Task.isCancelled && !(error is CancellationError) {
            Logger(subsystem: "pillar.sync", category: "labels").error("Label listing failed; keeping the stored labels")
            labelsOwed = true
            return
        }
        try Task.checkCancellation()
        try store.replaceLabels(labels)
        knownLabelIDs = Set(labels.map(\.id))
        syncsSinceLabels = 0
        labelsOwed = false
    }

    /// History from `historyID` applied without storing a history id, for a full sync to store once it is done.
    /// Tolerates Gmail having dropped that history already: then the id is nil.
    private func replay(from historyID: String) async throws -> (changed: Bool, historyID: String?) {
        do {
            let result = try await incrementalSync(from: historyID, storingHistoryID: false)
            return (result.applied, result.historyID)
        } catch GmailError.notFound {
            return (false, nil)
        }
    }

    /// Every thread id `threads.list` returns for the inbox, page by page.
    private func listInbox() async throws -> [String] {
        var ids: [String] = []
        var pageToken: String?
        repeat {
            let page = try await client.inboxThreads(pageToken: pageToken, maxResults: pageSize)
            ids += page.threads?.map(\.id) ?? []
            pageToken = page.nextPageToken
        } while pageToken != nil
        return ids
    }

    // MARK: Incremental sync

    /// Applies history from `startHistoryID`, one transaction a page. Returns whether it applied any record, and
    /// the history id it reached. With `storingHistoryID`, each page's transaction stores the id that page reached.
    @discardableResult
    private func incrementalSync(
        from startHistoryID: String, storingHistoryID: Bool = true
    ) async throws -> (applied: Bool, historyID: String) {
        let client = client
        var applied = false
        var reached = startHistoryID
        var pageToken: String?
        repeat {
            let page = try await client.history(
                startHistoryID: startHistoryID, pageToken: pageToken, maxResults: pageSize)
            let records = page.history ?? []
            let changes = HistoryChanges(records)
            // A label created since the last listing, now on a message: listed once the replay is done.
            if let known = knownLabelIDs, !changes.namedLabelIDs.isSubset(of: known) { labelsOwed = true }
            let candidates = try await resolvingThreads(changes.candidates)
            let plan = try plan(candidates.resolved)

            let threads = try await fetchThreads(plan.threads, format: .full)
            let messages = try await fetchEach(plan.messages) { request in
                (request.id, try await ignoringNotFound { try await client.message(id: request.id, format: request.format) })
            }
            pageToken = page.nextPageToken

            // Each thread fetched whole replaces its stored copy: with bodies if it is in the inbox, which is the
            // only way into it. One out of the inbox again by now still replaces a stored copy, as metadata, and a
            // 404 deletes it; one the store doesn't have stays out of the store.
            let stored = try store.messageIDs(inThreads: threads.map(\.0))
            var batch = try replacing(
                threads.filter { $0.1?.isInInbox == true || stored[$0.0] != nil }, bodies: { $0.isInInbox })
            let fullIDs = Set(plan.messages.filter { $0.format == .full }.map(\.id))
            let single = messages.compactMap(\.1)
            batch.merge(Self.batch(storing: single, withBodies: { fullIDs.contains($0.id) && !$0.isHidden }))
            let fetchedIDs = Set(batch.messages.map(\.id))
            batch.labelChanges = changes.labelChanges.compactMap { change in
                // A fetched message is already in its current state, so its label changes are left out.
                guard !fetchedIDs.contains(change.messageID) else { return nil }
                guard plan.outsideInbox.contains(change.messageID) else { return change }
                // A label change alone never brings a thread into the inbox (see the invariant).
                var change = change
                change.added.remove(Label.inboxID)
                change.removed.subtract(hiddenLabelIDs)
                return change
            }
            // A message named in the history but gone by the time it was fetched has been deleted.
            batch.deletedMessageIDs += Array(changes.deleted) + candidates.gone + messages.filter { $0.1 == nil }.map(\.0)
            // Mid-way, the last record applied, so an interrupted sync resumes after this page. At the end, the
            // mailbox's current history id.
            let pageReached = pageToken == nil ? (page.historyId ?? records.last?.id) : records.last?.id
            if let pageReached { reached = pageReached }
            if storingHistoryID { batch.historyID = pageReached }
            try apply(batch)
            applied = applied || !records.isEmpty
        } while pageToken != nil
        return (applied, reached)
    }

    /// Looks up, with `messages.get` (metadata), each candidate the history names without its thread id, so every
    /// candidate is planned by its thread. Gmail's history normally gives the thread id. Returns the candidates with
    /// their threads, and the ids of those that answered 404.
    private func resolvingThreads(
        _ candidates: [HistoryChanges.Candidate]
    ) async throws -> (resolved: [HistoryChanges.Candidate], gone: [String]) {
        let unknown = candidates.filter { $0.ref.threadId == nil }.map(\.ref.id)
        guard !unknown.isEmpty else { return (candidates, []) }
        let client = client
        let found = try await fetchEach(unknown) { id in
            (id, try await ignoringNotFound { try await client.message(id: id, format: .metadata) })
        }
        let messages = Dictionary(found.compactMap { id, message in message.map { (id, $0) } }) { first, _ in first }
        var resolved: [HistoryChanges.Candidate] = []
        var gone: [String] = []
        for var candidate in candidates {
            if candidate.ref.threadId == nil {
                guard let message = messages[candidate.ref.id] else {
                    gone.append(candidate.ref.id)
                    continue
                }
                candidate.ref = GmailRef(id: message.id, threadId: message.threadId, labelIds: message.labelIds)
            }
            resolved.append(candidate)
        }
        return (resolved, gone)
    }

    private struct MessageRequest: Sendable {
        var id: String
        var format: GmailClient.MessageFormat
    }

    private struct Plan {
        var threads: [String] = []
        var messages: [MessageRequest] = []
        /// Candidates in threads the store doesn't show in the inbox, whose label changes mustn't bring them in.
        var outsideInbox = Set<String>()
    }

    /// What to fetch for the messages a page of history adds, gives `INBOX` or unhides:
    /// - in a thread the store shows in the inbox: the message, in full if it is shown, else as metadata;
    /// - in any other thread, stored or not: the whole thread, if the message is in the inbox and shown (or its
    ///   labels are unknown). Otherwise nothing: mail outside the inbox isn't kept current (see the invariant).
    /// Every candidate has its thread id (`resolvingThreads(_:)`).
    private func plan(_ candidates: [HistoryChanges.Candidate]) throws -> Plan {
        let inInbox = try store.inboxStates(threadIDs: candidates.compactMap(\.ref.threadId))
        var plan = Plan()
        for candidate in candidates {
            let labels = Set(candidate.ref.labelIds ?? []).union(candidate.addsInbox ? [Label.inboxID] : [])
            let hidden = !labels.isDisjoint(with: hiddenLabelIDs)
            guard let threadID = candidate.ref.threadId else { continue }
            if inInbox[threadID] == true {
                plan.messages.append(MessageRequest(id: candidate.ref.id, format: hidden ? .metadata : .full))
                continue
            }
            plan.outsideInbox.insert(candidate.ref.id)
            if candidate.ref.labelIds == nil || (labels.contains(Label.inboxID) && !hidden),
               !plan.threads.contains(threadID) {
                plan.threads.append(threadID)
            }
        }
        return plan
    }

    // MARK: Helpers

    /// Checks for cancellation, then applies the batch: `cancel()` never leaves half a page written.
    private func apply(_ batch: SyncBatch) throws {
        try Task.checkCancellation()
        try store.apply(batch)
    }

    /// FR-27: fetches again, with `messages.get`, the stored mail migration v8 owes a new decoding (decision 0064)
    /// that no sync has stored since, whatever its labels, and stores its parts and search row afresh. It does
    /// nothing until the full sync v8 owes has finished: that sync stores the inbox's mail afresh, so each message is
    /// fetched again once, by the sync or by this pass. Works in batches of `redecodeBatchSize`, each stored in one
    /// transaction that takes its messages off the list, so a pass cut short, or one that fails on the network,
    /// carries on with the messages still listed at the next call. A permanent per-message failure leaves its
    /// stored body as it is and takes it off the list; transient, sign-in and authorization failures keep the batch owed.
    /// The engine starts it in the background after each sync (`startRedecode`); `cancel()` stops it.
    func redecodeStoredText() async throws {
        while true {
            let ids = try await store.messagesToRedecode(limit: redecodeBatchSize)
            if ids.isEmpty { return }
            let client = client
            let fetched = try await fetchEach(ids) { id in
                do {
                    return try await client.message(id: id)
                } catch GmailError.notFound {
                    return nil
                } catch GmailError.invalidResponse {
                    return nil
                } catch GmailError.http(status: 400, reason: _) {
                    return nil
                }
            }
            try Task.checkCancellation()
            try await store.applyRedecoded(
                Dictionary(fetched.map { ($0.id, $0.bodyParts) }, uniquingKeysWith: { _, last in last }), batch: ids)
        }
    }

    /// Starts `redecodeStoredText` beside the sync's result, unless a pass is still running. A failed pass is logged
    /// and tried again after the next sync. A sync that `cancel()` cut off starts none.
    private func startRedecode() {
        guard redecode == nil, !Task.isCancelled else { return }
        redecodeCount += 1
        let id = redecodeCount
        // At GRDB's own priority, as `MailStore.fillSearchIndex` runs: its async `read` and `write` hand connections
        // back at the calling task's priority, so from a lower one a main thread read could wait on it (decision 0065).
        let task = Task(priority: .userInitiated) { await self.runRedecode(id) }
        redecode = (id, task)
        #if DEBUG
        lastRedecode = task
        #endif
    }

    private func runRedecode(_ id: Int) async {
        defer { if redecode?.id == id { redecode = nil } }
        do {
            try await redecodeStoredText()
        } catch {
            Logger(subsystem: "pillar.sync", category: "redecode").error("Decoding stored mail again stopped; the next sync tries again")
        }
    }

    #if DEBUG
    /// For tests: waits for the last pass `startRedecode` started to end, cancelled or not.
    func waitForRedecode() async {
        await lastRedecode?.value
    }
    #endif

    /// FR-27, FR-34: starts fetching ahead the inline images of inbox mail (`InlineImageFetch`, decision 0071) beside
    /// the sync's result, which never waits for it. One that is still running runs once more when it ends instead,
    /// so the mail this sync stored is covered. A failed fetch never fails the sync: it is counted, logged without
    /// naming the mail, and tried again after the next sync. A sync that `cancel()` cut off starts none.
    private func startInlineImageFetch() {
        guard let attachments, !Task.isCancelled else { return }
        if inlineImages != nil {
            inlineImagesOwed = true
            return
        }
        inlineImagesCount += 1
        let id = inlineImagesCount
        let fetch = InlineImageFetch(store: store, cache: attachments)
        // At GRDB's own priority, as the redecode pass runs (decision 0065).
        let task = Task(priority: .userInitiated) { await self.runInlineImageFetch(fetch, id) }
        inlineImages = (id, task)
        #if DEBUG
        lastInlineImages = task
        #endif
    }

    private func runInlineImageFetch(_ fetch: InlineImageFetch, _ id: Int) async {
        defer { if inlineImages?.id == id { inlineImages = nil } }
        let log = Logger(subsystem: "pillar.sync", category: "inlineImages")
        repeat {
            inlineImagesOwed = false
            do {
                let result = try await fetch.run()
                // Counts only: no message id, address, subject or filename.
                if result.failed > 0 {
                    log.error("\(result.failed, privacy: .public) inline image fetches failed; the next sync tries again")
                } else if result.fetched > 0 {
                    log.info("Fetched \(result.fetched, privacy: .public) inline images ahead")
                }
                #if DEBUG
                onInlineImagesRun?(result)
                #endif
            } catch is CancellationError {
                return
            } catch {
                log.error("Fetching inline images ahead stopped; the next sync tries again")
            }
        } while inlineImagesOwed && inlineImages?.id == id && !Task.isCancelled
    }

    #if DEBUG
    /// For tests: waits for the last fetch ahead `startInlineImageFetch` started to end, cancelled or not.
    func waitForInlineImages() async {
        await lastInlineImages?.value
    }
    #endif

    /// Starts reading the DMARC verdicts of inbox mail stored without one (`VerdictBackfill`, decision 0132) beside
    /// the sync's result, which never waits for it. One that is still running runs once more when it ends instead. A
    /// sync that `cancel()` cut off starts none.
    private func startVerdictBackfill() {
        guard !Task.isCancelled else { return }
        // For the verdicts the sync itself stored.
        onVerifiedMail?()
        if verdictBackfill != nil {
            verdictBackfillOwed = true
            return
        }
        verdictBackfillCount += 1
        let id = verdictBackfillCount
        let backfill = VerdictBackfill(client: client, store: store, onStored: onVerifiedMail)
        // At GRDB's own priority, as the redecode pass runs (decision 0065).
        let task = Task(priority: .userInitiated) { await self.runVerdictBackfill(backfill, id) }
        verdictBackfill = (id, task)
        #if DEBUG
        lastVerdictBackfill = task
        #endif
    }

    private func runVerdictBackfill(_ backfill: VerdictBackfill, _ id: Int) async {
        defer { if verdictBackfill?.id == id { verdictBackfill = nil } }
        let log = Logger(subsystem: "pillar.sync", category: "verdicts")
        repeat {
            verdictBackfillOwed = false
            do {
                let result = try await backfill.run()
                // Counts only: no message id, address or domain.
                if result.stoppedEarly || result.skipped > 0 {
                    log.error("Read \(result.stored, privacy: .public) older verdicts, skipped \(result.skipped, privacy: .public), stopped early: \(result.stoppedEarly, privacy: .public); the next sync tries again")
                } else if result.stored > 0 {
                    log.info("Read \(result.stored, privacy: .public) older verdicts")
                }
            } catch is CancellationError {
                return
            } catch {
                log.error("Reading older verdicts stopped; the next sync tries again")
            }
        } while verdictBackfillOwed && verdictBackfill?.id == id && !Task.isCancelled
    }

    #if DEBUG
    /// For tests: waits for the last backfill `startVerdictBackfill` started to end, cancelled or not.
    func waitForVerdictBackfill() async {
        await lastVerdictBackfill?.value
    }
    #endif

    /// Fetches each thread, pairing its id with the thread, or nil when Gmail answers 404.
    private func fetchThreads(
        _ ids: [String], format: GmailClient.MessageFormat
    ) async throws -> [(String, GmailThread?)] {
        let client = client
        return try await fetchEach(ids) { id in
            (id, try await ignoringNotFound { try await client.thread(id: id, format: format) })
        }
    }

    /// A batch replacing each thread's stored copy with Gmail's: its messages stored, and stored messages it no
    /// longer has deleted (all of them for a thread that answered 404). Bodies are stored for the messages the thread
    /// shows, in the threads `bodies` picks.
    private func replacing(
        _ threads: [(String, GmailThread?)], bodies: (GmailThread) -> Bool = { _ in true }
    ) throws -> SyncBatch {
        let stored = try store.messageIDs(inThreads: threads.map(\.0))
        var batch = SyncBatch()
        for (threadID, thread) in threads {
            let messages = thread?.messages ?? []
            let withBodies = thread.map(bodies) ?? false
            batch.merge(Self.batch(storing: messages, withBodies: { withBodies && !$0.isHidden }))
            batch.deletedMessageIDs += stored[threadID, default: []].subtracting(messages.map(\.id))
        }
        return batch
    }

    /// A batch storing `messages`, and the body parts of those `withBodies` picks.
    private static func batch(storing messages: [GmailMessage], withBodies: (GmailMessage) -> Bool) -> SyncBatch {
        SyncBatch(
            messages: messages.map(\.storeMessage),
            bodyParts: Dictionary(
                messages.filter(withBodies).map { ($0.id, $0.bodyParts) }, uniquingKeysWith: { _, last in last }))
    }

    /// Runs `fetch` for each item, `fetchConcurrency` at a time, and returns the non-nil results in the items'
    /// order. The first error cancels the rest and is thrown.
    private func fetchEach<Item: Sendable, Value: Sendable>(
        _ items: [Item], _ fetch: @escaping @Sendable (Item) async throws -> Value?
    ) async throws -> [Value] {
        let width = max(1, fetchConcurrency)
        return try await withThrowingTaskGroup(of: (Int, Value?).self) { group in
            var results = [Value?](repeating: nil, count: items.count)
            var next = 0
            while next < items.count && next < width {
                let index = next
                group.addTask { (index, try await fetch(items[index])) }
                next += 1
            }
            while let (index, result) = try await group.next() {
                results[index] = result
                if next < items.count {
                    let index = next
                    group.addTask { (index, try await fetch(items[index])) }
                    next += 1
                }
            }
            return results.compactMap { $0 }
        }
    }
}

/// Messages with these labels are not shown in a thread (as `MailStore` decides), so their bodies aren't fetched.
private let hiddenLabelIDs: Set<String> = [Label.trashID, Label.spamID, Label.draftID]

extension GmailMessage {
    /// Whether the store hides the message from its thread: in Trash or Spam, or a draft.
    var isHidden: Bool { !Set(labelIds ?? []).isDisjoint(with: hiddenLabelIDs) }
}

extension GmailThread {
    /// True when a message the thread shows is labelled `INBOX`.
    fileprivate var isInInbox: Bool {
        (messages ?? []).contains { !$0.isHidden && ($0.labelIds ?? []).contains(Label.inboxID) }
    }
}

extension SyncBatch {
    /// Adds `other`'s messages, body parts, label changes and deletions. History ids are left alone.
    fileprivate mutating func merge(_ other: SyncBatch) {
        messages += other.messages
        bodyParts.merge(other.bodyParts) { _, new in new }
        labelChanges += other.labelChanges
        deletedMessageIDs += other.deletedMessageIDs
    }
}

/// Runs `call`, and returns nil when Gmail answers 404.
private func ignoringNotFound<Value>(_ call: () async throws -> Value) async throws -> Value? {
    do {
        return try await call()
    } catch GmailError.notFound {
        return nil
    }
}

/// The net effect of one page of history records, in their order.
struct HistoryChanges {
    /// A message the page adds, gives the `INBOX` label, or unhides (takes `TRASH`, `SPAM` or `DRAFT` off), as the
    /// history record names it.
    struct Candidate {
        var ref: GmailRef
        var addsInbox: Bool
    }

    /// In first-seen order, leaving out messages the page deletes.
    private(set) var candidates: [Candidate] = []
    private(set) var deleted = Set<String>()
    /// Every label id the records name, on a message added or in a label change.
    private(set) var namedLabelIDs = Set<String>()
    private var labels: [String: (added: Set<String>, removed: Set<String>)] = [:]
    private var labelOrder: [String] = []

    init(_ records: [GmailHistoryRecord]) {
        var seen: [String: Int] = [:]
        func candidate(_ ref: GmailRef, addsInbox: Bool) {
            if let index = seen[ref.id] {
                candidates[index].ref = ref
                candidates[index].addsInbox = candidates[index].addsInbox || addsInbox
            } else {
                seen[ref.id] = candidates.count
                candidates.append(Candidate(ref: ref, addsInbox: addsInbox))
            }
        }
        func change(_ id: String, add: [String] = [], remove: [String] = []) {
            if labels[id] == nil { labelOrder.append(id) }
            var entry = labels[id] ?? ([], [])
            // The later record wins for each label.
            for label in add { entry.added.insert(label); entry.removed.remove(label) }
            for label in remove { entry.removed.insert(label); entry.added.remove(label) }
            labels[id] = entry
        }

        for record in records {
            for entry in record.messagesAdded ?? [] {
                candidate(entry.message, addsInbox: false)
                namedLabelIDs.formUnion(entry.message.labelIds ?? [])
            }
            for entry in record.messagesDeleted ?? [] { deleted.insert(entry.message.id) }
            for entry in record.labelsAdded ?? [] {
                namedLabelIDs.formUnion(entry.labelIds)
                change(entry.message.id, add: entry.labelIds)
                if entry.labelIds.contains(Label.inboxID) { candidate(entry.message, addsInbox: true) }
            }
            for entry in record.labelsRemoved ?? [] {
                change(entry.message.id, remove: entry.labelIds)
                if !hiddenLabelIDs.isDisjoint(with: entry.labelIds) { candidate(entry.message, addsInbox: false) }
            }
        }
        candidates.removeAll { deleted.contains($0.ref.id) }
    }

    var labelChanges: [LabelChange] {
        labelOrder.compactMap { id in
            labels[id].map { LabelChange(messageID: id, added: $0.added, removed: $0.removed) }
        }
    }
}
