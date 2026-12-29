import Foundation
import Network
import PillarSync
import Synchronization

/// A TCP listener on the loopback that answers each connection over plain HTTP with `headers` and `body`, and keeps
/// the last request's head.
package final class BodyListener: Sendable {
    package let port: UInt16
    private let listener: NWListener
    private let head = Head()

    package var asked: String { head.value.withLock { $0 } }

    private final class Head: Sendable {
        let value = Mutex("")
    }

    /// A request for an image at the listener, as the app's fetch makes it.
    package var request: URLRequest { RemoteImageFetcher.request(for: URL(string: "http://127.0.0.1:\(port)/i.png")!) }

    /// `declared` is the length the answer gives, if it isn't the body's. The connection closes after the body all the same.
    package init(status: String = "200 OK", headers: String, body: Data, declared: Int? = nil) async throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        self.listener = listener
        let head = self.head
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, _, _ in
                // A connection can close with nothing sent, as when a proxy's challenge is refused.
                if let data, !data.isEmpty { head.value.withLock { $0 = String(decoding: data, as: UTF8.self) } }
                let answer = "HTTP/1.1 \(status)\r\n" + headers + "Content-Length: \(declared ?? body.count)\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(answer.utf8) + body, completion: .contentProcessed { _ in
                    connection.cancel()
                })
            }
        }
        let ready = AsyncStream<NWListener.State>.makeStream()
        listener.stateUpdateHandler = { ready.continuation.yield($0) }
        listener.start(queue: .global())
        for await state in ready.stream {
            if case .ready = state { break }
            if case .failed(let error) = state { throw error }
        }
        listener.stateUpdateHandler = nil
        guard let port = listener.port else { throw URLError(.cannotConnectToHost) }
        self.port = port.rawValue
    }

    package func stop() { listener.cancel() }
}
