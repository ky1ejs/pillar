import Foundation
import PillarStore
import PillarSync
import Synchronization

/// A sender that holds every send until the test releases it, then answers with a success whose From matches.
final class HeldSender: MailSender {
    private let state = Mutex<(calls: Int, held: [CheckedContinuation<Void, Never>])>((0, []))

    var calls: Int { state.withLock { $0.calls } }

    func send(_ mail: OutgoingMail, threadID: String?) async throws(SendError) -> SendResult {
        await withCheckedContinuation { continuation in
            state.withLock { state in
                state.calls += 1
                state.held.append(continuation)
            }
        }
        return .sent(SentMail(messageID: "m-held", threadID: "t-held", fromCheck: .matches))
    }

    func release() {
        let held = state.withLock { state in
            defer { state.held = [] }
            return state.held
        }
        for continuation in held { continuation.resume() }
    }
}

/// The fixture's send-as list: a primary address, an accepted alias and a pending one, made-up on example.com.
enum ComposeFixture {
    static let primary = SendAsAddress(
        address: "sam@example.com", displayName: "Sam Tester", isPrimary: true, isDefault: true)
    static let alias = SendAsAddress(
        address: "sam.alias@example.com", displayName: "Sam at Work", verificationStatus: "accepted")
    static let pending = SendAsAddress(
        address: "sam.pending@example.com", displayName: "Sam Pending", verificationStatus: "pending")

    static func store(_ addresses: [SendAsAddress] = [primary, alias, pending]) throws -> MailStore {
        let store = try MailStore.inMemory()
        try store.replaceSendAs(addresses)
        return store
    }
}

/// A photo picker item whose load the test holds until it releases it, then answers with `data`.
final class HeldPhoto: Sendable {
    private let data: Data?
    private let state = Mutex<(released: Bool, answered: Bool, held: [CheckedContinuation<Void, Never>])>(
        (false, false, []))

    init(_ data: Data?) { self.data = data }

    /// Whether the load has answered.
    var answered: Bool { state.withLock { $0.answered } }

    func release() {
        let held = state.withLock { state in
            state.released = true
            defer { state.held = [] }
            return state.held
        }
        for continuation in held { continuation.resume() }
    }

    @Sendable func load() async -> Data? {
        await withCheckedContinuation { continuation in
            let atOnce = state.withLock { state in
                if !state.released { state.held.append(continuation) }
                return state.released
            }
            if atOnce { continuation.resume() }
        }
        state.withLock { $0.answered = true }
        return data
    }
}

/// A file on disk, as the file importer hands one over.
func pickedFile(_ name: String, _ contents: Data) throws -> URL {
    let folder = FileManager.default.temporaryDirectory
        .appending(path: "PickedFile-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let url = folder.appending(path: name, directoryHint: .notDirectory)
    try contents.write(to: url)
    return url
}
