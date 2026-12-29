import Foundation
import PillarStore

/// Asks Gmail for the DMARC verdicts of inbox mail stored before the app read them, so a row can show its company's
/// icon without its thread being opened (decision 0132). `SyncEngine` runs it in the background after each sync that
/// succeeds. It asks for the header `ThreadFetcher.fetchMissingVerdicts` asks for and stores what that stores. Reading
/// a verdict isn't an open, so it records no domain, and the backfill itself asks only Gmail. What `onStored` starts, once
/// verdicts are in, asks the main domains of the companies they verify (decision 0157).
///
/// It reads the store, not a list of its own, so a run cut short, by sign-out, a lost connection or the app closing,
/// is carried on by the run after the next sync, which asks only for what is still owed.
struct VerdictBackfill: Sendable {
    /// What one run did, for tests and the log, which counts only: no id, address or domain.
    struct Result: Sendable, Equatable {
        var stored = 0
        /// Messages Gmail refused or no longer has, or answered with something unreadable. The next run asks again.
        var skipped = 0
        /// Whether a failure that isn't about one message ended the run early: no network, a rate limit or a server
        /// error that outlasted the client's retries, or a sign-in or access refusal.
        var stoppedEarly = false
    }

    let client: GmailClient
    let store: MailStore
    /// How many requests run at once.
    var width = 4
    /// Messages asked for between pauses. Each page is stored in one transaction, so the inbox is read again once a
    /// page and not once a message.
    var pageSize = 50
    /// The wait after a full page. Gmail allows a user 6,000 quota units a minute, and one of these requests costs 20.
    /// A page each 20 seconds is at most 150 requests, or 3,000 units, a minute: the other half stays free for syncs
    /// and for what the user opens.
    var pause = Duration.seconds(20)
    var sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    /// Told after each page that stored a verdict. It returns at once.
    var onStored: (@Sendable () -> Void)?

    /// Asks for each owed message, newest first. The store is read again for each page, so a message whose thread was
    /// opened or archived meanwhile isn't asked for. Throws only when the store fails or the run is cancelled, and
    /// stores nothing once it is cancelled.
    func run() async throws -> Result {
        var result = Result()
        var last: MessageWithoutVerdict?
        while true {
            let page = try await store.inboxMessagesWithoutVerdict(after: last, limit: pageSize)
            let answers = await ask(page)
            // Cancelled between this check and the write, the write still changes nothing after sign-out has erased
            // the store: its messages are gone.
            try Task.checkCancellation()
            try store.storeVerdicts(answers.verdicts)
            if !answers.verdicts.isEmpty { onStored?() }
            result.stored += answers.verdicts.count
            result.skipped += answers.skipped
            result.stoppedEarly = answers.stopped
            guard !answers.stopped, page.count == pageSize else { return result }
            last = page.last
            try await sleep(pause)
        }
    }

    private enum Answer: Sendable {
        case verdict(DMARCVerdict, messageID: String)
        case skipped
        case stop
    }

    /// Asks for each of `page`, `width` at a time. After a `stop` it starts no more, and those under way finish.
    private func ask(_ page: [MessageWithoutVerdict]) async -> (verdicts: [String: DMARCVerdict], skipped: Int, stopped: Bool) {
        await withTaskGroup(of: Answer.self) { group in
            var verdicts: [String: DMARCVerdict] = [:], skipped = 0, stopped = false
            var waiting = page.makeIterator()
            func startNext() {
                guard !stopped, !Task.isCancelled, let message = waiting.next() else { return }
                group.addTask { await ask(message) }
            }
            for _ in 0..<width { startNext() }
            while let answer = await group.next() {
                switch answer {
                case .verdict(let verdict, let messageID): verdicts[messageID] = verdict
                case .skipped: skipped += 1
                case .stop: stopped = true
                }
                startNext()
            }
            return (verdicts, skipped, stopped)
        }
    }

    /// The failures that are about one message are those of decision 0078. Any other would meet the next message too.
    private func ask(_ message: MessageWithoutVerdict) async -> Answer {
        do {
            let headers = try await client.authenticationResults(messageID: message.id)
            return .verdict(
                AuthenticationResults.dmarcVerdict(headers: headers, from: message.from), messageID: message.id)
        } catch GmailError.notFound, GmailError.invalidResponse, GmailError.http(status: 400, reason: _) {
            return .skipped
        } catch {
            return .stop
        }
    }
}
