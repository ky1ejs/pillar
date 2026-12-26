import Observation
import SwiftUI
import UIKit

/// The photos of the iPhone's contacts, by address, for the avatars (decision 0107). Read once access to Contacts is
/// allowed, and asked for only by `requestAccess()`, from Settings. What a lookup found, a photo or none, is kept in
/// memory until Contacts or the access to it changes, and written nowhere.
@Observable @MainActor
final class ContactPhotos {
    /// Where access stands, as last checked.
    private(set) var access: ContactsAccess
    /// Changes when the kept results are dropped, so avatars on screen look again.
    private(set) var version = 0

    @ObservationIgnored private let contacts: any ContactsProviding
    /// The finished lookups, by lowercased address; `.some(nil)` for an address with no photo.
    @ObservationIgnored private var kept: [String: UIImage?] = [:]
    @ObservationIgnored private var lookups: [String: Task<UIImage?, Never>] = [:]
    @ObservationIgnored private var watch: Task<Void, Never>?

    init(contacts: any ContactsProviding) {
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
    func photoInMemory(for address: String) -> UIImage? {
        access.canRead ? kept[address.lowercased()] ?? nil : nil
    }

    /// The photo for `address`, looked up unless that was done already; nil for none, or while access is missing.
    func photo(for address: String) async -> UIImage? {
        guard access.canRead else { return nil }
        let address = address.lowercased()
        if let result = kept[address] { return result }
        if let lookup = lookups[address] { return await lookup.value }
        let version = version
        let lookup = Task { [contacts] in
            await Self.decode(contacts.photo(for: address))
        }
        lookups[address] = lookup
        let photo = await lookup.value
        // Dropped meanwhile: what was found may be out of date, and the avatars are looking again.
        guard version == self.version else { return nil }
        lookups[address] = nil
        kept[address] = .some(photo)
        return photo
    }

    /// Off the main thread, and no larger than the circle needs at three pixels a point.
    private nonisolated static func decode(_ data: Data?) async -> UIImage? {
        guard let image = data.flatMap(UIImage.init(data:)) else { return nil }
        let pixels = CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
        let shrink = min(1, AvatarView.size * 3 / max(1, min(pixels.width, pixels.height)))
        return await image.byPreparingThumbnail(
            ofSize: CGSize(width: (pixels.width * shrink).rounded(.up), height: (pixels.height * shrink).rounded(.up)))
    }

    /// Forgets every result.
    func drop() {
        kept = [:]
        lookups = [:]
        version += 1
    }

    // MARK: Access

    /// Shows the system prompt if access was never asked.
    func requestAccess() async {
        guard access == .notAsked else { return }
        _ = await contacts.requestAccess()
        checkAccess()
    }

    /// Reads where access stands. It can change outside this type: compose asks too, and so does iOS Settings.
    func checkAccess() {
        let now = contacts.access
        guard now != access else { return }
        access = now
        drop()
    }
}

extension EnvironmentValues {
    /// Nil shows no contact photos.
    @Entry var contactPhotos: ContactPhotos?
}
