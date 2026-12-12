import Foundation
import Network
import Synchronization

/// Calls `onReturn` on the main actor each time the network becomes usable again after being down, so sign-in
/// can retry what waited on it (`AuthModel.resume()`).
final class NetworkMonitor: Sendable {
    private let monitor = NWPathMonitor()
    private let wasDown = Mutex(false)

    init(onReturn: @escaping @MainActor @Sendable () async -> Void) {
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self, self.networkReturned(path.status == .satisfied) else { return }
            Task { @MainActor in await onReturn() }
        }
        monitor.start(queue: DispatchQueue(label: "dev.kylejs.pillar.network"))
    }

    deinit {
        monitor.cancel()
    }

    /// Records the latest status; true when it is up after being down.
    private func networkReturned(_ up: Bool) -> Bool {
        wasDown.withLock { down in
            defer { down = !up }
            return down && up
        }
    }
}
