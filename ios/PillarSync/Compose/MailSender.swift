import Foundation
import PillarStore
import os
#if DEBUG
import Synchronization
#endif

/// Sends a composed mail (FR-23, part of FR-24). The live sender records an immutable snapshot before dispatch.
/// Until reconnect replay lands (PILLAR-169), a send that cannot reach Gmail still leaves the draft to the caller.
///
/// The live sender (`MailSenders.gmail`) sends through Gmail's `messages.send`; tests and the compose screen's
/// previews use `FakeMailSender`.
public protocol MailSender: Sendable {
    /// Sends `mail`, into the Gmail thread `threadID` for a reply or a forward, or as a new thread when nil.
    ///
    /// Refuses a From the account may not send from before any request. Once Gmail has taken the mail it returns,
    /// whatever the From check after it finds: a From Gmail changed is flagged in `SentMail.fromCheck`, not thrown,
    /// since the mail has gone.
    func send(_ mail: OutgoingMail, threadID: String?) async throws(SendError) -> SentMail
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
    public static func gmail(client: GmailClient, store: MailStore) -> any MailSender {
        GmailMailSender(client: client, store: store)
    }
}

/// Sends through `messages.send`, in four steps:
///
/// 1. The From must be one of the store's sendable addresses (the primary and every accepted alias), else
///    `SendError.refusedAddress` before any request.
/// 2. `MIMEBuilder` builds the message. Its `Message-ID` comes from the draft, so every try of one draft carries
///    the same id. The message and its attachments are stored together before dispatch.
/// 3. `messages.send`, sent once. After an answer that leaves the outcome unknown (a network error once the
///    request may have left, a 5xx, or a success that didn't decode), the sender looks the mail up by its
///    `Message-ID` (`messages.list`, `rfc822msgid:`) and sends again only when Gmail doesn't have it, up to
///    `maxSends` tries in all.
/// 4. `messages.get` in metadata format reads back the `From` Gmail used and compares its address with the draft's.
struct GmailMailSender: MailSender {
    /// Gmail's limit on a sent message, attachments and encoding included (`OutgoingMail.maxMessageBytes`).
    static let maxMessageBytes = OutgoingMail.maxMessageBytes
    /// Tries of `messages.send` for one mail, the first included.
    static let maxSends = 3
    /// Waits before each further look-up after a miss, while Gmail's search may not yet see a mail it took.
    static let lookUpWaits: [Duration] = [.seconds(1), .seconds(2), .seconds(4)]

    let client: GmailClient
    let store: MailStore
    /// The time the `Date` header gives. Tests pass a fixed one.
    var now: @Sendable () -> Date = { .now }

    func send(_ mail: OutgoingMail, threadID: String?) async throws(SendError) -> SentMail {
        let session = store.outgoingSessionMark()
        try checkFrom(mail.from)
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
                draftID: mail.draftID, messageID: built.messageID, threadID: threadID, mime: built.data, session: session)
        } catch {
            throw .localStorage
        }
        guard inserted else { throw .unconfirmed }

        let log = Logger(subsystem: "dev.kylejs.pillar", category: "compose")
        let sent: SentMail
        do {
            sent = try await dispatch(built, threadID: threadID, from: mail.from, session: session)
        } catch let failure {
            guard failure != .unconfirmed else { throw failure }
            do {
                try store.deleteOutgoingSend(draftID: mail.draftID, session: session)
            } catch {
                do {
                    try store.markOutgoingSendRefused(draftID: mail.draftID, session: session)
                } catch {
                    // The row still has no durable outcome. Keep the duplicate-send guard in force.
                    log.error("couldn't record the outgoing refusal")
                    throw .unconfirmed
                }
            }
            throw failure
        }

        do {
            try store.deleteOutgoingSend(draftID: mail.draftID, session: session)
        } catch {
            log.error("couldn't remove the outgoing message")
        }
        return sent
    }

    private func dispatch(
        _ built: BuiltMessage, threadID: String?, from: EmailAddress, session: Int
    ) async throws(SendError) -> SentMail {
        let raw = built.base64URL
        for attempt in 1...Self.maxSends {
            guard session == store.outgoingSessionMark() else { throw .unconfirmed }
            let failure: SendError
            do {
                let sent = try await client.send(raw: raw, threadID: threadID)
                return await readBack(messageID: sent.id, threadID: sent.threadId, from: from)
            } catch {
                switch Self.outcome(of: error) {
                case .notSent(let error):
                    throw error
                case .unknown(let error):
                    failure = error
                }
            }
            // The outcome is unknown: send again only if Gmail doesn't have the mail.
            let found: GmailRef?
            do {
                found = try await lookUp(built.messageID)
            } catch {
                throw .unconfirmed
            }
            if let found {
                return await readBack(messageID: found.id, threadID: found.threadId ?? threadID, from: from)
            }
            if attempt == Self.maxSends { throw failure }
        }
        throw .unconfirmed
    }

    /// The sent mail, looked up by its `Message-ID`. Gmail's search can lag a mail it has just taken, so a miss is
    /// looked up again after each of `lookUpWaits` before it counts.
    private func lookUp(_ messageID: String) async throws -> GmailRef? {
        for wait in [Duration.zero] + Self.lookUpWaits {
            try await client.retry.sleep(wait)
            let found = try await client.messages(matching: "rfc822msgid:\(Self.bare(messageID))").first
            if found != nil { return found }
        }
        return nil
    }

    private func checkFrom(_ from: EmailAddress) throws(SendError) {
        let sendable: [SendAsAddress]
        do {
            sendable = try store.sendableAddresses()
        } catch {
            // With no list to check against, the address can't be shown to be one Gmail will send from.
            throw .refusedAddress
        }
        guard sendable.contains(where: { $0.address.caseInsensitiveCompare(from.address) == .orderedSame }) else {
            throw .refusedAddress
        }
    }

    /// The sent message's `From` against the draft's. A failed read-back leaves the check `unchecked`, since the mail
    /// has gone either way.
    private func readBack(messageID: String, threadID: String?, from: EmailAddress) async -> SentMail {
        guard let message = try? await client.message(id: messageID, format: .metadata) else {
            return SentMail(messageID: messageID, threadID: threadID ?? "", fromCheck: .unchecked)
        }
        let header = message.payload?.headers?.first { $0.name.caseInsensitiveCompare("From") == .orderedSame }
        let check: SentMail.FromCheck
        if let sentFrom = header.flatMap({ EmailAddressParser.list($0.value).first })?.address {
            check = sentFrom.caseInsensitiveCompare(from.address) == .orderedSame
                ? .matches : .differs(sentFrom: sentFrom)
        } else {
            check = .unchecked
        }
        return SentMail(messageID: messageID, threadID: message.threadId, fromCheck: check)
    }

    private enum Outcome {
        /// Gmail doesn't have the mail.
        case notSent(SendError)
        /// Gmail may have the mail. The error is the one to give if a look-up shows it doesn't.
        case unknown(SendError)
    }

    private static func outcome(of error: any Error) -> Outcome {
        switch error {
        case let error as URLError:
            return neverLeft.contains(error.code) ? .notSent(.noConnection) : .unknown(.noConnection)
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
            case .http(let status, let reason) where (500..<600).contains(status):
                return .unknown(.gmailRefused(status: status, reason: reason))
            case .http(let status, let reason):
                return .notSent(.gmailRefused(status: status, reason: reason))
            case .invalidResponse:
                // A success that didn't decode: Gmail may have taken the mail.
                return .unknown(.unconfirmed)
            }
        default:
            return .unknown(.unconfirmed)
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

    public func send(_ mail: OutgoingMail, threadID: String?) async throws(SendError) -> SentMail {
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
        return try result.get()
    }
}
#endif
