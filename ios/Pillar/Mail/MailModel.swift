import Foundation
import GRDB
import Observation
import PillarAvatars
import PillarContacts
import PillarStore
import PillarSync
import os

/// Brings the store up to date. `SyncEngine` in the app; tests pass one that fails or waits.
protocol MailSyncing: Sendable {
    @discardableResult func sync() async throws -> SyncEngine.Outcome
    /// Stops a running sync before its next store write.
    func cancelSync() async
    /// Stops sync and archive delivery for account teardown.
    func cancel() async
    func archive(threadID: String, accountID: String) async throws
    func bulkEdit(threadIDs: Set<String>, accountID: String, edit: BulkMailboxEdit) async throws
    func trash(threadID: String, accountID: String, visibleMessageIDs: Set<String>?) async throws
    func setSnooze(threadID: String, accountID: String, returnAt: Date?) async throws
    func setLabel(threadID: String, accountID: String, labelID: String, add: Bool) async throws
    func markRead(threadID: String, accountID: String, messageIDs: Set<String>) async throws
}

#if DEBUG
extension MailSyncing {
    func archive(threadID: String, accountID: String) async throws {
        throw CancellationError()
    }

    func bulkEdit(threadIDs: Set<String>, accountID: String, edit: BulkMailboxEdit) async throws {
        throw CancellationError()
    }

    func trash(threadID: String, accountID: String, visibleMessageIDs: Set<String>?) async throws {
        throw CancellationError()
    }

    func setSnooze(threadID: String, accountID: String, returnAt: Date?) async throws {
        throw CancellationError()
    }

    func setLabel(threadID: String, accountID: String, labelID: String, add: Bool) async throws {
        throw CancellationError()
    }

    func markRead(threadID: String, accountID: String, messageIDs: Set<String>) async throws {
        throw CancellationError()
    }
}
#endif

extension SyncEngine: MailSyncing {}

/// Fetches from Gmail what a thread lacks as it opens. `ThreadFetcher` in the app; tests pass one that fails or waits.
protocol ThreadFetching: Sendable {
    /// Fetches the thread whole and stores it: a search result out of the inbox (decision 0070). Throws
    /// `GmailError.notFound` when Gmail no longer has the thread, after deleting the stored copy.
    func fetch(threadID: String) async throws
    /// Fetches and stores the DMARC verdicts of the thread's messages stored without one (decision 0099).
    func fetchMissingVerdicts(threadID: String) async throws
}

extension ThreadFetcher: ThreadFetching {}

/// The signed-in mail: the inbox as the store's observation gives it, and the syncs that fill the store.
///
/// The inbox renders from the store alone (NFR-2). A sync only writes the store, and the observation passes the
/// change on, so no view waits on the network.
@Observable @MainActor
final class MailModel {
    /// What the inbox shows when it has no threads, or `.threads` when it has some.
    enum Content: Equatable {
        case threads
        /// No sync has finished yet, so there is nothing to show while the first one runs.
        case firstSync
        /// No sync has finished, and the last one failed.
        case failed(String)
        /// A sync has finished and the inbox has no mail.
        case empty
    }

    let store: MailStore
    /// The sync a silent push runs too (`SilentPushHandler`).
    let syncer: any MailSyncing
    /// The bytes of stored messages' parts, such as inline images (decision 0053). Emptied with the store.
    let attachments: any AttachmentCaching
    let remoteImageCache: RemoteImageCache?
    /// The pictures of the companies whose verified mail is in the inbox or was opened; nil where none are fetched
    /// (decisions 0106 and 0157).
    let domainIcons: DomainIcons?
    /// Sends what compose writes.
    let sender: any MailSender
    /// Compose's one local draft, deleted with the rest of the account's mail.
    let drafts: DraftStore
    /// The inbox's search over the stored mail, and over Gmail with All Mail on.
    let search: SearchModel
    /// Fetches a search result out of the inbox as it opens; nil where the app can't reach Gmail.
    let threadFetcher: (any ThreadFetching)?
    /// The phone's Contacts, for compose's suggestions once allowed (decision 0105); nil for none.
    let contacts: (any ContactsProviding)?
    /// The contacts' photos for the avatars, once Contacts is allowed (decision 0108); nil for none.
    let contactPhotos: ContactPhotos?

    /// The inbox, newest first, as the store last delivered it.
    private(set) var threads: [InboxThread] = []
    private(set) var userLabels: [Label] = []
    /// Why the last sync failed, until one succeeds.
    private var syncFailure: (any Error)?
    /// Whether the store holds a finished sync, so an empty inbox means no mail rather than mail still to come.
    private(set) var hasSynced: Bool
    private(set) var syncsRunning = 0

    private var outgoingActivity: [MailStore.OutgoingOutcome] = []
    @ObservationIgnored private var outgoingObservation: AnyDatabaseCancellable?
    @ObservationIgnored private var observation: AnyDatabaseCancellable?
    @ObservationIgnored private var labelObservation: AnyDatabaseCancellable?
    @ObservationIgnored private let log = Logger(subsystem: "dev.kylejs.pillar", category: "mail")
    /// Closes the open compose sheet's model. Nil, as the next, while no compose is built on this mail.
    @ObservationIgnored private var closeCompose: (@MainActor () -> Void)?
    /// Forgets a `mailto:` link that waits to open in compose.
    @ObservationIgnored private var forgetComposeLink: (@MainActor () -> Void)?

    init(
        store: MailStore, syncer: any MailSyncing, attachments: any AttachmentCaching, sender: any MailSender,
        drafts: DraftStore, gmailSearch: (any GmailSearching)? = nil, threadFetcher: (any ThreadFetching)? = nil,
        remoteImageCache: RemoteImageCache? = nil, contacts: (any ContactsProviding)? = nil,
        domainIcons: DomainIcons? = nil, sharedMailboxes: SharedMailboxDomains? = .bundled
    ) {
        self.store = store
        self.contacts = contacts
        contactPhotos = contacts.map { ContactPhotos(contacts: $0) }
        self.syncer = syncer
        self.attachments = attachments
        self.remoteImageCache = remoteImageCache
        self.domainIcons = domainIcons
        self.sender = sender
        self.drafts = drafts
        self.threadFetcher = threadFetcher
        search = SearchModel(searcher: StoredMailSearch(store: store), gmail: gmailSearch)
        hasSynced = (try? store.hasSynced()) ?? false
        drafts.recoverOutgoingSends(in: store)
        // The list may have grown with this version of the app. Before the first frame, so no row shows a listed
        // domain's icon.
        if let sharedMailboxes {
            do { try store.forgetOpenedDomains(where: sharedMailboxes.contains) } catch {
                log.error("couldn't forget listed domains: \(Self.diagnostic(for: error), privacy: .public)")
            }
        }
        // Immediate: the first value is read here, so a launch with cached mail shows it on its first frame.
        observation = MailStore.inbox.start(
            in: store.reader, scheduling: .immediate,
            onError: { [log] error in log.error("inbox observation failed: \(String(describing: error), privacy: .public)") },
            onChange: { [weak self] threads in self?.threads = threads })
        outgoingObservation = MailStore.outgoingActivity.start(
            in: store.reader, scheduling: .immediate,
            onError: { [log] _ in log.error("outgoing mail observation failed") },
            onChange: { [weak self] activity in self?.outgoingActivity = activity })
        labelObservation = MailStore.userLabelCatalog.start(
            in: store.reader, scheduling: .immediate,
            onError: { [log] error in log.error("label observation failed: \(String(describing: error), privacy: .public)") },
            onChange: { [weak self] labels in self?.userLabels = labels })
    }

    /// The model of the thread `route` opens.
    func thread(for route: ThreadRoute) -> ThreadModel {
        ThreadModel(threadID: route.threadID, store: store, attachments: attachments,
                    fetcher: route.fromSearch ? threadFetcher : nil, verdictFetcher: threadFetcher,
                    domainIcons: domainIcons)
    }

    #if DEBUG
    /// For tests and previews: a model whose part bytes come from an empty `FakeAttachmentCache`, sends to a
    /// `FakeMailSender` and a draft file of its own.
    convenience init(store: MailStore, syncer: any MailSyncing) {
        self.init(store: store, syncer: syncer, attachments: FakeAttachmentCache())
    }

    /// For tests and previews: a model whose sends go to a `FakeMailSender`, with a draft file of its own.
    convenience init(store: MailStore, syncer: any MailSyncing, attachments: any AttachmentCaching) {
        self.init(store: store, syncer: syncer, attachments: attachments, sender: FakeMailSender(), drafts: .temporary())
    }
    #endif

    var isSyncing: Bool { syncsRunning > 0 }

    /// Whether the store holds mail to show, or a finished sync of an empty inbox. The inbox shows from it at
    /// launch without waiting for sign-in's restore (NFR-2).
    var hasCachedMail: Bool { hasSynced || !threads.isEmpty }

    /// Whether Gmail refused a sync for a missing scope after Google had said the scope was granted and a retry
    /// with the token Google then gave was refused the same way. Asking Google again can't help then (it answers
    /// "already granted" with no sheet), so the inbox says to sign out and in instead. Cleared by a sync that succeeds.
    private(set) var gmailRefusesDespiteGrant = false

    /// What the last sync's failure means for the mail on this iPhone, until a sync succeeds.
    var syncError: String? {
        guard let syncFailure else { return nil }
        if gmailRefusesDespiteGrant, case GmailError.http(let status, let reason?) = syncFailure,
           reason.kind == .missingScope {
            return Self.refusedDespiteGrantMessage + " (Gmail answered \(status), \(reason).)"
        }
        return Self.message(for: syncFailure, hasMailToRead: !threads.isEmpty)
    }

    static let refusedDespiteGrantMessage = "Google says Pillar has access to Gmail, but Gmail still refuses it for "
        + "a missing permission. Sign out in Settings and sign in again, ticking the Gmail box on Google's page."

    /// Whether the last sync failed because the account didn't give Pillar access to Gmail: Google reported the Gmail
    /// scope missing from the grant (`AccessTokenError.missingGmailAccess`), or Gmail refused a call for a missing
    /// scope. The inbox then offers to ask Google for it again (`AuthModel.requestGmailAccess()`), unless that
    /// has been shown not to help (`gmailRefusesDespiteGrant`).
    var needsGmailAccess: Bool { syncFailure.map(Self.needsGmailAccess) ?? false }

    /// Whether the inbox offers "Give Pillar Access to Gmail".
    var offersGmailAccess: Bool { needsGmailAccess && !gmailRefusesDespiteGrant }

    /// The inbox's "Give Pillar Access to Gmail": `request` asks Google (`AuthModel.requestGmailAccess()`), and once
    /// it says access is granted, one sync runs, asking Google for its token again (GoogleSignIn 10.1.0 has no
    /// public forced refresh: `refreshTokensIfNeeded` refreshes only within a minute of expiry, and an add-scopes
    /// sheet replaces the tokens). `googleListedTheScope`: whether Google
    /// said the scope was granted before asking, so the request showed no sheet. If Gmail still refuses that sync
    /// for a missing scope, the inbox says so and points at signing out and in (`gmailRefusesDespiteGrant`).
    func grantGmailAccess(googleListedTheScope: Bool, request: () async -> Bool) async {
        guard await request() else { return }
        await refresh()
        if googleListedTheScope, let failure = syncFailure, case GmailError.http(_, let reason?) = failure,
           reason.kind == .missingScope {
            log.notice("Gmail still refuses for a missing scope that Google lists as granted")
            gmailRefusesDespiteGrant = true
        }
    }

    /// The heading of the inbox's placeholder when no sync has finished and the last one failed.
    var failureTitle: String {
        guard let error = syncFailure else { return "Mail Couldn't Load" }
        if Self.needsGmailAccess(error) { return "Gmail Access Needed" }
        if case GmailError.http(_, let reason?) = error, reason.kind == .apiDisabled { return "Gmail API Not Enabled" }
        return "Mail Couldn't Load"
    }

    /// The last sync failure, as a bug report carries it (`BugReporting`): the error's type and, for a refusal from
    /// Gmail, its status and machine reason codes. Never Gmail's message text and never mail. Nil once a sync
    /// succeeds.
    var lastFailureDiagnostic: String? { syncFailure.map(Self.diagnostic(for:)) }

    /// The note above the list, in every state but `.failed`, whose placeholder says it instead. So a failed sync
    /// over an empty cached inbox isn't read as no mail.
    var syncNote: String? {
        if case .failed = content { return nil }
        return syncError
    }

    var outgoingNotes: [String] {
        var notes: [String] = []
        if outgoingActivity.contains(.queued) {
            notes.append("Mail queued until Gmail is reachable.")
        }
        if outgoingActivity.contains(.pending) {
            notes.append("Some mail is awaiting confirmation. Check Sent in Gmail if it stays here.")
        }
        if outgoingActivity.contains(.replayRefused) {
            notes.append("Pillar couldn’t send some queued mail. The messages are saved on this device.")
        }
        if outgoingActivity.contains(.deliveredFromAnother) {
            notes.append("Gmail sent queued mail from another address. Check Sent in Gmail.")
        }
        return notes
    }

    var content: Content {
        if !threads.isEmpty { return .threads }
        if hasSynced { return .empty }
        if !isSyncing, let syncError { return .failed(syncError) }
        return .firstSync
    }

    /// Syncs, for pull to refresh, a foreground and the inbox's first appearance. Returns when the sync ends.
    func refresh() async {
        drafts.recoverOutgoingSends(in: store)
        syncsRunning += 1
        defer { syncsRunning -= 1 }
        do {
            try await syncer.sync()
            hasSynced = true
            syncFailure = nil
            gmailRefusesDespiteGrant = false
            await removeFilesOfDeletedMessages()
        } catch is CancellationError {
            // Sign-out cancelled it; `eraseAll()` resets the state.
        } catch {
            log.error("sync failed: \(String(describing: error), privacy: .public)")
            syncFailure = error
        }
    }

    /// Sets what `eraseAll()` and `startOver(keepingStore:)` call in compose, which this model doesn't know. Once only:
    /// a second compose on this mail would leave the first one's sheet open through a sign-out.
    func setComposeHooks(close: @escaping @MainActor () -> Void, forgetLink: @escaping @MainActor () -> Void) {
        assert(closeCompose == nil, "This mail already has a compose")
        closeCompose = close
        forgetComposeLink = forgetLink
    }

    /// The sign-out hook: closes the open compose model, stops any sync and deletes the account's mail, the draft
    /// with it. Safe to run more than once.
    func eraseAll() async throws {
        closeCompose?()
        forgetComposeLink?()
        contactPhotos?.drop()
        domainIcons?.cancelRequests()
        search.end()
        await syncer.cancel()
        guard !store.isUnavailableFallback else { throw CocoaError(.fileWriteUnknown) }
        try store.eraseAll()
        drafts.delete()
        await removeAllFiles()
        hasSynced = false
        syncFailure = nil
        gmailRefusesDespiteGrant = false
    }

    /// After a sync: drops the files of messages the store no longer holds (decision 0053).
    private func removeFilesOfDeletedMessages() async {
        do {
            try await attachments.removeFilesOfDeletedMessages()
        } catch {
            log.error("couldn't remove deleted messages' files: \(String(describing: error), privacy: .public)")
        }
    }

    /// With the store erased: stops every fetch of part bytes and removes every file, so none of the account's
    /// bytes outlive it (decision 0053).
    private func removeAllFiles() async {
        do {
            try await remoteImageCache?.removeAllFiles()
        } catch {
            log.error("couldn't remove the remote image files: \(String(describing: error), privacy: .public)")
        }
        do {
            try await domainIcons?.removeAll()
        } catch {
            log.error("couldn't remove the domain icon files: \(String(describing: error), privacy: .public)")
        }
        do {
            try await attachments.removeAllFiles()
        } catch {
            log.error("couldn't remove the attachment files: \(String(describing: error), privacy: .public)")
        }
    }

    #if DEBUG
    /// A UI test's scenario switch (`UITestScenarios`): stops any sync and starts over as a launch would, on the
    /// store emptied or, as with `--pillar-keep-store`, as the last scenario left it.
    func startOver(keepingStore: Bool) async {
        forgetComposeLink?()
        search.end()
        await syncer.cancel()
        if !keepingStore {
            drafts.delete()
            do {
                try store.eraseAll()
            } catch {
                log.error("couldn't erase the store: \(String(describing: error), privacy: .public)")
            }
            // At once, so the next scenario's views never show a row the erase took away.
            threads = []
            await removeAllFiles()
        }
        hasSynced = (try? store.hasSynced()) ?? false
        syncFailure = nil
        gmailRefusesDespiteGrant = false
    }
    #endif

    /// What the inbox says when a sync fails. `hasMailToRead`: whether the inbox holds mail that can be read.
    /// A refusal from Gmail names its status and reason codes (`GmailErrorReason`), never Gmail's message text.
    static func message(for error: any Error, hasMailToRead: Bool = true) -> String {
        switch error {
        case is URLError, AccessTokenError.refreshUnavailable:
            hasMailToRead
                ? "Gmail can't be reached. Mail on this iPhone can still be read."
                : "Gmail can't be reached. Check your connection and try again."
        case GmailError.needsSignIn, AccessTokenError.needsSignIn:
            "Sign in again to get new mail."
        case AccessTokenError.missingGmailAccess:
            "Pillar wasn't given access to Gmail: Google says the sign-in didn't grant it (its box on Google's "
                + "consent page can be left unticked). Give Pillar access to read and organise your mail to get it."
        case GmailError.http(let status, let reason):
            refusalMessage(status: status, reason: reason)
        default:
            "Mail couldn't be updated."
        }
    }

    private static func refusalMessage(status: Int, reason: GmailErrorReason?) -> String {
        let code = "Gmail answered \(status)" + (reason.map { ", \($0)" } ?? ", with no reason given")
        switch reason?.kind {
        case .apiDisabled?:
            return "The Gmail API isn't enabled in the Google Cloud project of Pillar's sign-in client, so Gmail "
                + "refuses every request. The project's owner enables it in the Google Cloud console, then tries "
                + "again. (\(code).)"
        case .missingScope?:
            return "Pillar wasn't given access to Gmail: Google says the sign-in doesn't carry it. Give Pillar "
                + "access to read and organise your mail to get it. (\(code).)"
        case .rateLimited?:
            return "Gmail is limiting requests right now. Try again in a few minutes. (\(code).)"
        case .other?, nil:
            return "Gmail refused the request. \(code)."
        }
    }

    private static func needsGmailAccess(_ error: any Error) -> Bool {
        switch error {
        case AccessTokenError.missingGmailAccess: true
        case GmailError.http(_, let reason?): reason.kind == .missingScope
        default: false
        }
    }

    /// The error's type and codes only: for a bug report, which must carry no mail and no text from Gmail.
    static func diagnostic(for error: any Error) -> String {
        switch error {
        case GmailError.http(let status, let reason):
            "GmailError.http status=\(status) reason=\(reason?.description ?? "none")"
        case let error as GmailError:
            "GmailError.\(error)"
        case let error as AccessTokenError:
            "AccessTokenError.\(error)"
        case let error as URLError:
            "URLError code=\(error.code.rawValue)"
        default:
            "\(type(of: error))"
        }
    }
}

/// One thread's messages as the store's observation gives them, for the thread view. Reads only the store, so a
/// cached thread opens with no network (FR-34).
///
/// Opened from search results with a `fetcher`, a thread the store doesn't show in the inbox is fetched whole from
/// Gmail and stored as it opens, since sync doesn't keep such a thread current (decision 0070). The stored copy,
/// if any, shows meanwhile; with no connection it stays as it is. A thread the store doesn't hold at all shows a
/// message with a retry when the fetch fails.
@Observable @MainActor
final class ThreadModel {
    /// Fetching the thread from Gmail as it opens.
    enum Fetch: Equatable {
        /// No fetch is owed or running: an inbox thread, one opened from the inbox, or one fetched already.
        case idle
        case fetching
        /// The fetch failed and the store has nothing of the thread to show. The message says why.
        case failed(String)
    }

    let threadID: String
    /// Where the thread's inline images and attachments come from.
    let attachments: any AttachmentCaching
    /// Opens the thread's attachments, fetching each on its first tap.
    let opener: AttachmentOpener
    private(set) var messages: [ThreadMessage] = []
    private(set) var fetchState = Fetch.idle
    @ObservationIgnored private var observation: AnyDatabaseCancellable?
    @ObservationIgnored private let store: MailStore
    @ObservationIgnored private let fetcher: (any ThreadFetching)?
    @ObservationIgnored private let verdictFetcher: (any ThreadFetching)?
    @ObservationIgnored private let sharedMailboxes: SharedMailboxDomains?
    @ObservationIgnored private let domainIcons: DomainIcons?
    @ObservationIgnored private var fetched = false
    /// The messages marked read since the thread opened.
    @ObservationIgnored private var markedRead: Set<String> = []

    /// - Parameters:
    ///   - fetcher: given for a thread opened from search results, which `fetchIfOutOfInbox()` fetches.
    ///   - verdictFetcher: given for every thread where the app can reach Gmail, for `fetchMissingVerdicts()`.
    ///   - sharedMailboxes: the domains never recorded as a company's. With no list, none is recorded.
    ///   - domainIcons: asks each recorded domain for its icon, once.
    init(
        threadID: String, store: MailStore, attachments: any AttachmentCaching, fetcher: (any ThreadFetching)? = nil,
        verdictFetcher: (any ThreadFetching)? = nil, sharedMailboxes: SharedMailboxDomains? = SharedMailboxDomains.bundled,
        domainIcons: DomainIcons? = nil
    ) {
        self.threadID = threadID
        self.attachments = attachments
        self.store = store
        self.fetcher = fetcher
        self.verdictFetcher = verdictFetcher
        self.sharedMailboxes = sharedMailboxes
        self.domainIcons = domainIcons
        opener = AttachmentOpener(cache: attachments)
        observation = MailStore.threadMessages(id: threadID).start(
            in: store.reader, scheduling: .immediate,
            onError: { error in
                Logger(subsystem: "dev.kylejs.pillar", category: "mail")
                    .error("thread observation failed: \(String(describing: error), privacy: .public)")
            },
            onChange: { [weak self] messages in self?.messages = messages })
    }

    /// The subject of the thread's first message.
    var subject: String { messages.first?.message.headers.subject ?? "" }

    /// As the thread view appears: with a fetcher, fetches the thread from Gmail and stores it, unless the store
    /// shows it in the inbox, which sync keeps current. Once per model; `retry()` tries again after a failure.
    func fetchIfOutOfInbox() async {
        guard let fetcher, !fetched, fetchState == .idle else { return }
        let threadID = threadID
        if (try? store.inboxStates(threadIDs: [threadID]))?[threadID] == true { return }
        fetchState = .fetching
        do {
            // Off the main actor: the fetch writes the store.
            try await Task.detached(priority: .userInitiated) { try await fetcher.fetch(threadID: threadID) }.value
            fetched = true
            fetchState = .idle
        } catch GmailError.notFound {
            // Gone from Gmail: the fetcher has deleted any stored copy, though `messages` may still hold it until
            // the observation delivers the deletion. Say so whatever the timing.
            fetchState = .failed(Self.message(for: GmailError.notFound))
        } catch {
            Logger(subsystem: "dev.kylejs.pillar", category: "mail")
                .error("thread fetch failed: \(MailModel.diagnostic(for: error), privacy: .public)")
            // A stored copy opens as it is (no connection, say); with nothing stored, say why, with a retry.
            fetchState = messages.isEmpty ? .failed(Self.message(for: error)) : .idle
            if !messages.isEmpty { fetched = true }
        }
    }

    /// Tries the failed fetch again.
    func retry() async {
        guard case .failed = fetchState else { return }
        fetchState = .idle
        await fetchIfOutOfInbox()
    }

    /// As the thread view appears: gets Gmail's DMARC result for the thread's messages stored before the app read it
    /// (decision 0099). A failure, such as no connection, changes nothing on screen; the next open asks again.
    func fetchMissingVerdicts() async {
        guard let verdictFetcher else { return }
        let threadID = threadID
        do {
            // Off the main actor: the fetch writes the store.
            try await Task.detached(priority: .userInitiated) {
                try await verdictFetcher.fetchMissingVerdicts(threadID: threadID)
            }.value
        } catch {
            Logger(subsystem: "dev.kylejs.pillar", category: "mail")
                .notice("verdict fetch failed: \(MailModel.diagnostic(for: error), privacy: .public)")
        }
    }

    /// The shown messages to mark read: those unread, but for any marked since the thread opened. One of those that is
    /// unread again was made so in another client, which this open must not undo.
    var unreadMessageIDs: Set<String> {
        Set(messages.filter { $0.message.labelIDs.contains(Label.unreadID) }.map(\.id)).subtracting(markedRead)
    }

    /// Marks `messageIDs`, which the thread view has on screen, as read with `mark` (decision 0163). A failure shows
    /// nothing: they stay unread, and are tried again when the app is next in use on this thread or it is next opened.
    func markRead(_ messageIDs: Set<String>, using mark: (Set<String>) async throws -> Void) async {
        guard !messageIDs.isEmpty else { return }
        markedRead.formUnion(messageIDs)
        do {
            try await mark(messageIDs)
        } catch {
            markedRead.subtract(messageIDs)
            Logger(subsystem: "dev.kylejs.pillar", category: "mail")
                .error("couldn't mark a thread read: \(MailModel.diagnostic(for: error), privacy: .public)")
        }
    }

    /// The shown messages Gmail found a DMARC pass for.
    var verifiedMessageIDs: [String] {
        messages.filter { $0.message.dmarcVerdict == .pass }.map(\.id)
    }

    /// Records the company domains of `messageIDs`, which the thread view has on screen, as opened (decision 0099), and
    /// has each asked for its icon if it still has to be. Only this asks a host below a company's main domain (decision
    /// 0157).
    func recordOpenedDomains(of messageIDs: [String]) async {
        guard !messageIDs.isEmpty, let sharedMailboxes else { return }
        let store = store
        do {
            // Off the main actor: a sync may hold the store's writer.
            let domains = try await Task.detached(priority: .userInitiated) {
                try store.recordOpenedDomains(messageIDs: messageIDs, at: .now, isShared: sharedMailboxes.contains)
            }.value
            domainIcons?.opened(domains)
        } catch {
            Logger(subsystem: "dev.kylejs.pillar", category: "mail")
                .error("couldn't record opened domains: \(MailModel.diagnostic(for: error), privacy: .public)")
        }
    }

    /// What the thread view says when a thread the store doesn't hold couldn't be fetched.
    static func message(for error: any Error) -> String {
        switch error {
        case GmailError.notFound:
            "This conversation is no longer in Gmail."
        case is ThreadFetcher.StoreKeptChanging:
            "Mail kept changing while this conversation was loading. Try again once the sync finishes."
        case is URLError, AccessTokenError.refreshUnavailable:
            "This conversation isn't on this iPhone, and Gmail can't be reached. Check your connection and try again."
        default:
            "This conversation couldn't be loaded from Gmail. " + MailModel.message(for: error, hasMailToRead: false)
        }
    }
}
