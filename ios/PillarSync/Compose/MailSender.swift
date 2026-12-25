import Foundation
import PillarStore
import os
#if DEBUG
import Synchronization
#endif

/// Sends a composed mail (FR-23, part of FR-24). The live sender records an immutable snapshot before dispatch.
/// A send that could not leave the phone is queued for reconnect.
///
/// The live sender (`MailSenders.gmail`) sends through Gmail's `messages.send`; tests and the compose screen's
/// previews use `FakeMailSender`.
public protocol MailSender: Sendable {
    /// Sends `mail` into `threadID` or starts a new thread when it is nil. Returns `.queued` when the durable
    /// snapshot is waiting for a connection.
    ///
    /// Refuses a From the account may not send from before any request. Once Gmail has taken the mail it returns,
    /// whatever the From check after it finds: a From Gmail changed is flagged in `SentMail.fromCheck`, not thrown,
    /// since the mail has gone.
    func send(_ mail: OutgoingMail, threadID: String?) async throws(SendError) -> SendResult
}

public enum SendResult: Sendable, Equatable {
    case sent(SentMail)
    case queued
}

/// A mail Gmail has taken.
public struct SentMail: Sendable, Equatable {
    /// Gmail's id of the sent message.
    // periphery:ignore - compose, reply and forward (PILLAR-130, 131) need only `fromCheck`: a reply names its
    // thread before the send, so nothing in the app reads the ids back yet. The send service's tests read them.
    public var messageID: String
    /// Gmail's id of the thread it is in: the reply's thread, or a new one.
    // periphery:ignore - as `messageID`.
    public var threadID: String
    public var fromCheck: FromCheck

    public init(messageID: String, threadID: String, fromCheck: FromCheck) {
        self.messageID = messageID
        self.threadID = threadID
        self.fromCheck = fromCheck
    }

    /// What the `From` Gmail sent the mail with says against the From that was picked (FR-23).
    public enum FromCheck: Sendable, Equatable {
        /// Gmail used the address picked.
        case matches
        /// Gmail used another address, such as the primary one for an alias it no longer lets the account use.
        case differs(sentFrom: String)
        /// The sent message couldn't be read back, so which `From` Gmail used isn't known. The mail has gone.
        case unchecked
    }
}

/// Why a send didn't go. Every case but `unconfirmed` means Gmail doesn't have the mail. The cases carry no mail
/// content, so they can be logged and reported.
public enum SendError: Error, Sendable, Equatable {
    /// Gmail couldn't be reached.
    case noConnection
    /// The outgoing message could not be stored before dispatch.
    case localStorage
    /// The account has to sign in again, or grant the Gmail scope.
    case needsSignIn
    /// The From isn't one of the account's sendable addresses (`MailStore.sendableAddresses()`): refused before any
    /// request.
    case refusedAddress
    /// Gmail answered with a refusal, with its reason codes when it gave any.
    case gmailRefused(status: Int, reason: GmailErrorReason?)
    /// The message is over Gmail's size limit.
    case tooLarge
    /// The mail can't be written as a message, such as an address that isn't one (`MIMEBuildError`).
    case invalidMail(MIMEBuildError)
    /// The send's outcome is unknown: Gmail may have the mail, and looking it up failed too. Sending again could
    /// send it twice, so the caller says to check the Sent folder first.
    case unconfirmed
}

public enum MailSenders {
    /// The sender the app uses: Gmail through `client`, From checked against `store`'s sendable addresses.
    public static func gmail(client: GmailClient, store: MailStore, syncer: SyncEngine? = nil) -> any MailSender {
        GmailMailSender(client: client, store: store, wakeReplay: { date, session in
            await syncer?.outgoingQueued(at: date, session: session)
        })
    }
}

/// Dispatches immutable snapshots through Gmail. A missing receipt leaves the snapshot eligible only for lookup.
struct GmailMailSender: MailSender {
    /// Gmail's limit on a sent message, attachments and encoding included.
    static let maxMessageBytes = OutgoingMail.maxMessageBytes

    let client: GmailClient
    let store: MailStore
    /// The clock for the Date header and outgoing retry deadlines.
    var now: @Sendable () -> Date = { .now }
    var wakeReplay: @Sendable (Date, Int) async -> Void = { _, _ in }

    func send(_ mail: OutgoingMail, threadID: String?) async throws(SendError) -> SendResult {
        guard !store.isUnavailableFallback else { throw .localStorage }
        let session = store.outgoingSessionMark()
        try checkFrom(mail.from.address)
        let built: BuiltMessage
        do {
            built = try MIMEBuilder.build(mail, date: now())
        } catch {
            throw .invalidMail(error)
        }
        guard built.data.count <= Self.maxMessageBytes else { throw .tooLarge }

        let inserted: Bool
        do {
            inserted = try store.insertOutgoingSend(
                draftID: mail.draftID, messageID: built.messageID, threadID: threadID, mime: built.data,
                session: session, fromAddress: mail.from.address)
        } catch {
            throw .localStorage
        }
        guard inserted else { throw .unconfirmed }

        let sent: GmailRef
        do {
            sent = try await dispatch(built, threadID: threadID, session: session)
        } catch {
            switch error {
            case .notSent(.noConnection), .cancelledBeforeDispatch:
                try await settle(mail.draftID, as: .queued, session: session)
                await wakeReplay(now(), session)
                return .queued
            case .rateLimited(let limit):
                let date = retryDate(after: limit, previousLimits: 0)
                try await settle(mail.draftID, as: .queued, session: session, rateLimitedUntil: date)
                await wakeReplay(date, session)
                return .queued
            case .unknown:
                throw .unconfirmed
            case .notSent(let failure):
                try await settle(mail.draftID, as: .refused, session: session)
                throw failure
            }
        }

        try await settle(mail.draftID, as: .delivered, session: session)
        return .sent(await readBack(messageID: sent.id, threadID: sent.threadId, from: mail.from.address))
    }

    /// One bounded pass run by Gmail sync on reconnect, launch, foreground or manual refresh.
    func replay() async {
        let session = store.outgoingSessionMark()
        do {
            let outgoingSends = try store.outgoingSends(session: session)
            let startedAt = now()
            // Arm the next deadline before a receipt lookup can pause this pass.
            if let nextRetry = outgoingSends
                .compactMap({ $0.outcome == .queued ? $0.retryAt : nil }).filter({ $0 > startedAt }).min() {
                await wakeReplay(nextRetry, session)
            }
            for outgoing in outgoingSends {
                try checkSession(session)
                if outgoing.outcome == .queued, let retryAt = outgoing.retryAt, retryAt > startedAt { continue }
                // A search miss is never proof of non-delivery. Only the durable queued state permits a POST.
                if let sent = try await lookUp(outgoing.messageID, session: session) {
                    // A queued row also needs to be claimed before it can be settled.
                    if outgoing.outcome == .queued,
                       try await store.claimOutgoingSend(outgoing, session: session) == nil { continue }
                    try await recordReplayReceipt(sent, outgoing: outgoing, session: session)
                } else if outgoing.outcome == .queued {
                    try await deliverQueued(outgoing, session: session)
                }
            }
        } catch is CancellationError {
            return
        } catch {
            Logger(subsystem: "dev.kylejs.pillar", category: "compose").notice("outgoing replay paused")
        }
    }

    private func deliverQueued(_ outgoing: MailStore.OutgoingSend, session: Int) async throws {
        try checkSession(session)
        guard let mime = try await store.claimOutgoingSend(outgoing, session: session) else { return }
        if let from = outgoing.fromAddress {
            do {
                try checkFrom(from)
            } catch {
                try await settle(outgoing.draftID, as: .replayRefused, session: session)
                return
            }
        }
        let built = BuiltMessage(messageID: outgoing.messageID, data: mime)
        let sent: GmailRef
        do {
            sent = try await dispatch(built, threadID: outgoing.threadID, session: session)
        } catch {
            switch error {
            case .cancelledBeforeDispatch:
                try await settle(outgoing.draftID, as: .queued, session: session)
                throw CancellationError()
            case .notSent(.noConnection), .notSent(.needsSignIn):
                try await settle(outgoing.draftID, as: .queued, session: session)
                throw error
            case .rateLimited(let limit):
                let date = retryDate(after: limit, previousLimits: outgoing.rateLimitCount)
                try await settle(outgoing.draftID, as: .queued, session: session, rateLimitedUntil: date)
                await wakeReplay(date, session)
                return
            case .unknown:
                return
            case .notSent:
                try await settle(outgoing.draftID, as: .replayRefused, session: session)
                return
            }
        }
        try await recordReplayReceipt(sent, outgoing: outgoing, session: session)
    }

    private func recordReplayReceipt(
        _ sent: GmailRef, outgoing: MailStore.OutgoingSend, session: Int
    ) async throws {
        var outcome = MailStore.OutgoingOutcome.delivered
        if let from = outgoing.fromAddress {
            let receipt = await readBack(messageID: sent.id, threadID: sent.threadId, from: from)
            if case .differs = receipt.fromCheck { outcome = .deliveredFromAnother }
        }
        try await settle(outgoing.draftID, as: outcome, session: session)
    }

    private func retryDate(after limit: GmailClient.SendRateLimit, previousLimits: Int) -> Date {
        let exponentialDelay = client.retry.initialDelay * (1 << min(previousLimits, 16))
        let delay = max(min(exponentialDelay, client.retry.maxDelay), limit.retryAfter ?? .zero)
        let (seconds, attoseconds) = delay.components
        return now().addingTimeInterval(Double(seconds) + Double(attoseconds) / 1e18)
    }

    private func settle(
        _ draftID: UUID, as outcome: MailStore.OutgoingOutcome, session: Int, rateLimitedUntil: Date? = nil
    ) async throws(SendError) {
        do {
            guard store.outgoingSessionMark() == session else { throw SendError.unconfirmed }
            // A cancelled sync still owns the claim. Record any known transport result before it exits.
            try await Task {
                try await store.settleOutgoingSend(draftID: draftID, outcome: outcome, session: session,
                                                   rateLimitedUntil: rateLimitedUntil)
            }.value
        } catch {
            Logger(subsystem: "dev.kylejs.pillar", category: "compose").error("couldn't record the outgoing result")
            throw .unconfirmed
        }
    }

    private func dispatch(
        _ built: BuiltMessage, threadID: String?, session: Int
    ) async throws(DispatchFailure) -> GmailRef {
        do {
            let sent = try await client.send(raw: built.base64URL, threadID: threadID) { try checkSession(session) }
            return GmailRef(id: sent.id, threadId: sent.threadId, labelIds: nil)
        } catch let limit as GmailClient.SendRateLimit {
            throw .rateLimited(limit)
        } catch is GmailClient.SendCancelledBeforeDispatch {
            throw .cancelledBeforeDispatch
        } catch {
            let failure = Self.outcome(of: error)
            if case .unknown = failure,
               let found = try? await lookUp(built.messageID, session: session) { return found }
            throw failure
        }
    }

    private func checkSession(_ session: Int) throws {
        guard !Task.isCancelled, store.outgoingSessionMark() == session else { throw CancellationError() }
    }

    private func lookUp(_ messageID: String, session: Int) async throws -> GmailRef? {
        try checkSession(session)
        let messages = try await client.messages(matching: "rfc822msgid:\(Self.bare(messageID))", labelID: "SENT")
        try checkSession(session)
        return messages.first
    }

    private func checkFrom(_ from: String) throws(SendError) {
        let sendable: [SendAsAddress]
        do {
            sendable = try store.sendableAddresses()
        } catch {
            // With no list to check against, the address can't be shown to be one Gmail will send from.
            throw .refusedAddress
        }
        guard sendable.contains(where: { $0.address.caseInsensitiveCompare(from) == .orderedSame }) else {
            throw .refusedAddress
        }
    }

    /// The sent message's `From` against the draft's. A failed read-back leaves the check `unchecked`, since the mail
    /// has gone either way.
    private func readBack(messageID: String, threadID: String?, from: String) async -> SentMail {
        guard let message = try? await client.message(id: messageID, format: .metadata) else {
            return SentMail(messageID: messageID, threadID: threadID ?? "", fromCheck: .unchecked)
        }
        let header = message.payload?.headers?.first { $0.name.caseInsensitiveCompare("From") == .orderedSame }
        let check: SentMail.FromCheck
        if let sentFrom = header.flatMap({ EmailAddressParser.list($0.value).first })?.address {
            check = sentFrom.caseInsensitiveCompare(from) == .orderedSame
                ? .matches : .differs(sentFrom: sentFrom)
        } else {
            check = .unchecked
        }
        return SentMail(messageID: messageID, threadID: message.threadId, fromCheck: check)
    }

    private enum DispatchFailure: Error {
        /// Gmail doesn't have the mail.
        case notSent(SendError)
        case cancelledBeforeDispatch
        case rateLimited(GmailClient.SendRateLimit)
        /// Gmail may have the mail.
        case unknown
    }

    private static func outcome(of error: any Error) -> DispatchFailure {
        switch error {
        case let error as URLError:
            return neverLeft.contains(error.code) ? .notSent(.noConnection) : .unknown
        case let error as AccessTokenError:
            return .notSent(error == .refreshUnavailable ? .noConnection : .needsSignIn)
        case let error as GmailError:
            switch error {
            case .needsSignIn:
                return .notSent(.needsSignIn)
            case .notFound:
                // The thread id names no thread Gmail has.
                return .notSent(.gmailRefused(status: 404, reason: nil))
            case .http(413, _):
                return .notSent(.tooLarge)
            case .http(403, let reason?) where reason.kind == .missingScope:
                return .notSent(.needsSignIn)
            case .http(let status, _) where status == 408 || !(400..<500).contains(status):
                return .unknown
            case .http(let status, let reason):
                return .notSent(.gmailRefused(status: status, reason: reason))
            case .invalidResponse:
                // A success that didn't decode: Gmail may have taken the mail.
                return .unknown
            }
        default:
            return .unknown
        }
    }

    /// Network errors raised before a request leaves the phone, so Gmail can't have the mail. A failed TLS handshake,
    /// as behind a captive portal, is one.
    private static let neverLeft: Set<URLError.Code> = [
        .notConnectedToInternet, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .internationalRoamingOff,
        .dataNotAllowed, .callIsActive, .secureConnectionFailed, .serverCertificateUntrusted,
        .serverCertificateHasBadDate, .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot,
        .clientCertificateRejected, .clientCertificateRequired,
    ]

    /// A message id without its angle brackets, as `rfc822msgid:` takes it.
    private static func bare(_ messageID: String) -> String {
        messageID.trimmingCharacters(in: CharacterSet(charactersIn: "<> "))
    }
}

#if DEBUG
/// Debug builds only: a `MailSender` that sends nothing, for tests, previews and the fake-data mode. It refuses a
/// From outside `sendable`, as the live sender does, records every mail it takes, and answers each send with the
/// next queued outcome, or a success whose From matches.
public final class FakeMailSender: MailSender {
    public struct Sent: Sendable, Equatable {
        public var mail: OutgoingMail
        public var threadID: String?
    }

    private let state: Mutex<(sent: [Sent], outcomes: [Result<SentMail, SendError>])>
    private let sendable: [String]

    /// - Parameter sendable: the addresses it sends from, as the fixture's send-as list has them by default.
    public init(sendable: [String] = ["sam@example.com", "sam.alias@example.com"]) {
        self.sendable = sendable
        state = Mutex(([], []))
    }

    /// Every mail taken, in order. A refused or failed one isn't here.
    public var sent: [Sent] { state.withLock { $0.sent } }

    /// Answers the next sends with `outcomes`, one each, before it answers with a success again.
    public func answer(_ outcomes: [Result<SentMail, SendError>]) {
        state.withLock { $0.outcomes += outcomes }
    }

    public func send(_ mail: OutgoingMail, threadID: String?) async throws(SendError) -> SendResult {
        guard sendable.contains(where: { $0.caseInsensitiveCompare(mail.from.address) == .orderedSame }) else {
            throw .refusedAddress
        }
        let result: Result<SentMail, SendError> = state.withLock { state in
            let outcome = state.outcomes.isEmpty ? nil : state.outcomes.removeFirst()
            let result = outcome ?? .success(SentMail(
                messageID: "sent-\(state.sent.count + 1)", threadID: threadID ?? "thread-sent-\(state.sent.count + 1)",
                fromCheck: .matches))
            if case .success = result { state.sent.append(Sent(mail: mail, threadID: threadID)) }
            return result
        }
        return .sent(try result.get())
    }
}
#endif
