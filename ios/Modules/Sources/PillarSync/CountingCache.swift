#if DEBUG
import Foundation
import PillarStore

/// Debug builds only, for tests. FR-27: a message with an HTML body that shows part 2, a PNG, by `cid:`, and has a PDF
/// attachment.
public enum InlineFixture {
    public static let messageID = "m-inline"
    public static let contentID = "logo.1@mail.example.com"
    public static let html = "<p id='t'>Hello</p><img id='logo' src='cid:\(contentID)' alt=''><p>After the logo.</p>"

    public static let parts = [
        MessagePart(partID: "1", mimeType: "text/html", text: html, size: html.utf8.count),
        MessagePart(partID: "2", mimeType: "image/png", filename: "logo.png", attachmentID: "att-2",
                    size: FakeGmailServer.logo.count, contentID: contentID, isInline: true),
        MessagePart(partID: "3", mimeType: "application/pdf", filename: "agenda.pdf", attachmentID: "att-3", size: 9),
    ]
}

/// Debug builds only, for tests: an attachment cache that counts the fetches it makes. A part it holds "on disk" is
/// served with no fetch; any other part is fetched from `remote`, the way Gmail would serve it, as the network allows: at once, failing as
/// with no connection, or once the test releases it.
public actor CountingCache: AttachmentCaching {
    public enum Network: Sendable { case online, offline, held }

    private let folder = FileManager.default.temporaryDirectory
        .appending(path: "CountingCache-\(UUID().uuidString)", directoryHint: .isDirectory)
    private var onDisk: [String: Data]
    private let remote: [String: Data]
    private var network: Network
    private var held: [CheckedContinuation<Void, Never>] = []
    /// Fetches made, one for each request of a part that wasn't on disk.
    public private(set) var fetches = 0

    /// `onDisk` and `remote`: bytes by part id, all of message `InlineFixture.messageID`.
    public init(onDisk: [String: Data] = [:], remote: [String: Data] = [:], network: Network = .online) {
        self.onDisk = onDisk
        self.remote = remote
        self.network = network
    }

    public var heldFetches: Int { held.count }

    public func file(messageID: String, partID: String) async throws -> URL {
        guard messageID == InlineFixture.messageID else { throw GmailError.notFound }
        if let data = onDisk[partID] { return try write(data, partID) }
        fetches += 1
        switch network {
        case .online: break
        case .offline: throw URLError(.notConnectedToInternet)
        case .held: await withCheckedContinuation { held.append($0) }
        }
        guard let data = remote[partID] else { throw GmailError.notFound }
        onDisk[partID] = data
        return try write(data, partID)
    }

    /// Lets every held fetch go on, and later ones at once.
    public func release() {
        network = .online
        for continuation in held { continuation.resume() }
        held = []
    }

    private func write(_ data: Data, _ partID: String) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: partID)
        try data.write(to: url, options: .atomic)
        return url
    }

    public func removeFilesOfDeletedMessages() async throws {}
    public func removeAllFiles() async throws {}
}
#endif
