import PillarSync
import Foundation
import Security
import Synchronization

/// Small secrets the app keeps between launches. The app's own is the iOS Keychain (NFR-10), through PillarAuthLive; nothing secret goes
/// in UserDefaults or the local store.
public protocol SecretStore: Sendable {
    func read(_ key: String) throws -> Data?
    func write(_ data: Data, for key: String) throws
    func delete(_ key: String) throws
}

package struct KeychainError: LogSafeError, Equatable {
    // periphery:ignore - read only where Periphery can't see: by the synthesised `==`, and when the error is
    // logged or shown in a debugger, where the OSStatus says what the Keychain refused.
    package var status: OSStatus

    package init(status: OSStatus) {
        self.status = status
    }
}

/// Secrets in memory only, for UI tests and previews, and for a build whose sign-in isn't configured.
public final class InMemorySecretStore: SecretStore {
    private let items = Mutex<[String: Data]>([:])

    public init() {}

    public func read(_ key: String) throws -> Data? {
        items.withLock { $0[key] }
    }

    public func write(_ data: Data, for key: String) throws {
        items.withLock { $0[key] = data }
    }

    public func delete(_ key: String) throws {
        _ = items.withLock { $0.removeValue(forKey: key) }
    }
}
