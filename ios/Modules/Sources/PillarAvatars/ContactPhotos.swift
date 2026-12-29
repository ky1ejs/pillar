import CoreGraphics
import Foundation
import ImageIO
import Observation
import PillarContacts
import SwiftUI

/// The photos of the iPhone's contacts, by address, for the avatars (decision 0108). Read once access to Contacts is
/// allowed, and asked for only by `requestAccess()`, from Settings. What a lookup found, a photo or none, is kept in
/// memory until Contacts or the access to it changes, or may have, and written nowhere.
@Observable @MainActor
public final class ContactPhotos {
    /// Where access stands, as last checked.
    public private(set) var access: ContactsAccess
    /// Changes when the kept results are dropped, so avatars on screen look again.
    private(set) var version = 0 {
        didSet { changes.send() }
    }
    @ObservationIgnored let changes = AvatarChanges()

    @ObservationIgnored private let contacts: any ContactsProviding
    /// The finished lookups, by lowercased address; `.some(nil)` for an address with no photo.
    @ObservationIgnored private var kept: [String: CGImage?] = [:]
    /// The lookups that are out. One leaves when it ends, when no avatar waits for it, or when the results are dropped.
    @ObservationIgnored private var lookups: [String: Lookup] = [:]
    @ObservationIgnored private var watch: Task<Void, Never>?

    @MainActor private final class Lookup {
        let task: Task<CGImage?, Never>
        /// How many avatars wait for it.
        var waiting = 0

        init(task: Task<CGImage?, Never>) { self.task = task }
    }

    public init(contacts: any ContactsProviding) {
        self.contacts = contacts
        access = contacts.access
        let changes = contacts.changes()
        watch = Task { [weak self] in
            for await _ in changes {
                guard let self else { return }
                access = contacts.access
                drop()
            }
        }
    }

    deinit { watch?.cancel() }

    // MARK: Photos

    /// The photo for `address` if a lookup has found one already.
    func photoInMemory(for address: String) -> CGImage? {
        access.canRead ? kept[address.lowercased()] ?? nil : nil
    }

    /// The photo for `address`, looked up unless that was done already; nil for none, or while access is missing. Avatars
    /// that ask for one address share a lookup, which is cancelled once the tasks of all of them are. Also nil when the
    /// results are dropped meanwhile: `version` has changed then.
    func photo(for address: String) async -> CGImage? {
        guard access.canRead else { return nil }
        let address = address.lowercased()
        if let result = kept[address] { return result }
        let lookup = lookups[address] ?? startLookup(for: address)
        lookup.waiting += 1
        return await withTaskCancellationHandler {
            await lookup.task.value
        } onCancel: {
            Task { @MainActor in self.stopWaiting(for: lookup, of: address) }
        }
    }

    private func startLookup(for address: String) -> Lookup {
        let lookup = Lookup(task: Task { [weak self, contacts] in
            let photo = await Self.decode(contacts.photo(for: address))
            // A cancelled lookup says nothing about the address, and one from before a drop may be out of date.
            guard let self, !Task.isCancelled else { return nil }
            lookups[address] = nil
            kept[address] = .some(photo)
            return photo
        })
        lookups[address] = lookup
        return lookup
    }

    private func stopWaiting(for lookup: Lookup, of address: String) {
        lookup.waiting -= 1
        guard lookup.waiting == 0, lookups[address] === lookup else { return }
        lookup.task.cancel()
        lookups[address] = nil
    }

    /// Off the main thread, and no larger than the circle needs at three pixels a point.
    private nonisolated static func decode(_ data: Data?) async -> CGImage? {
        guard let source = data.flatMap({ CGImageSourceCreateWithData($0 as CFData, nil) }),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Double,
              let height = properties[kCGImagePropertyPixelHeight] as? Double else { return nil }
        let shrink = min(1, AvatarView.size * 3 / max(1, min(width, height)))
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            // Upright, whatever way up the file holds it.
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: (max(width, height) * shrink).rounded(.up),
        ] as CFDictionary)
    }

    /// Forgets every result, and cancels the lookups that are out.
    public func drop() {
        kept = [:]
        for lookup in lookups.values { lookup.task.cancel() }
        lookups = [:]
        version += 1
    }

    // MARK: Access

    /// Shows the system prompt if access was never asked.
    public func requestAccess() async {
        guard access == .notAsked else { return }
        _ = await contacts.requestAccess()
        checkAccess()
    }

    /// Reads where access stands, and drops the results if it changed. It can change outside this type: compose asks too,
    /// and so does iOS Settings. With limited access the results always go: iOS doesn't say when Kyle changes which
    /// contacts Pillar may see.
    public func checkAccess() {
        let now = contacts.access
        guard now != access || now == .limited else { return }
        access = now
        drop()
    }
}

extension EnvironmentValues {
    /// Nil shows no contact photos.
    @Entry public var contactPhotos: ContactPhotos?
}
