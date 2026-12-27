import Foundation
import Network
import Synchronization

/// Calls `onReturn` on the main actor when the network becomes usable again after being down.
final class NetworkMonitor: Sendable {
    typealias PathUpdate = @Sendable (Bool) -> Void
    typealias WatchPaths = (@escaping PathUpdate) -> @Sendable () -> Void

    private let stopWatching: @Sendable () -> Void

    init(watchPaths: WatchPaths = NetworkMonitor.watchSystemPaths,
         onReturn: @escaping @MainActor @Sendable () async -> Void) {
        let wasDown = Mutex(false)
        stopWatching = watchPaths { up in
            let returned = wasDown.withLock { down in
                defer { down = !up }
                return down && up
            }
            if returned { Task { await onReturn() } }
        }
    }

    deinit {
        stopWatching()
    }

    /// Whether the network is usable now.
    static func isUp() async -> Bool {
        for await path in NWPathMonitor() { return path.status == .satisfied }
        return false
    }

    static func watchSystemPaths(_ update: @escaping PathUpdate) -> @Sendable () -> Void {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { update($0.status == .satisfied) }
        monitor.start(queue: DispatchQueue(label: "dev.kylejs.pillar.network"))
        return { monitor.cancel() }
    }
}
