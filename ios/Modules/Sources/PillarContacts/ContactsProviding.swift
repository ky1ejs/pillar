import Contacts
import Foundation
import PillarStore
#if DEBUG
import Synchronization
#endif

/// Where Contacts access stands, for compose's suggestions (PILLAR-207, decision 0105) and contact photos (decision
/// 0108). Restricted access, which a device policy sets, counts as denied: neither can be asked again from the app.
public enum ContactsAccess: Sendable, Equatable {
    /// Never asked: compose offers a "Suggest from Contacts" row and Settings a "Show contact photos" row, and only a
    /// tap on one of them asks.
    case notAsked
    case allowed
    /// Allowed for the contacts Kyle picked in the system prompt.
    case limited
    case denied

    /// Whether contacts can be read: fully or for a limited set.
    public var canRead: Bool { self == .allowed || self == .limited }
}

/// The phone's Contacts, as compose's suggestions and the avatars use them: the access state, a request for access, the
/// people whose name or address matches typed text, one result per address, and the photo for an address. Read on the
/// phone only, at lookup time. Nothing read here is written anywhere until Kyle picks an address, and only photos are
/// kept, in memory (`ContactPhotos`). The app's launch picks the live type or, in Debug builds' fake-data mode and in
/// every test, `FakeContacts` (`AppEnvironment.makeMail`).
public protocol ContactsProviding: Sendable {
    var access: ContactsAccess { get }
    /// Shows the system prompt when access was never asked, and answers the access that follows.
    func requestAccess() async -> ContactsAccess
    /// The people matching `text` as stored mail's people match (`ContactMatch`), one per address, in no set order;
    /// none unless access allows reading. Never on the caller's thread.
    func people(matching text: String) async -> [RecipientSuggestion]
    /// The thumbnail of a contact with `address`, compared without case; nil when no such contact has one, and unless
    /// access allows reading. Never on the caller's thread. What it answers a cancelled task means nothing.
    func photo(for address: String) async -> Data?
    /// An element each time iOS says that Contacts changed, until its reader stops.
    func changes() -> AsyncStream<Void>
}

/// The match rule of stored mail's lookup (`RecipientLookup` in PillarStore, decision 0102), for a contact: the
/// typed text, trimmed and ignoring case, is a prefix of the address, of its domain after the `@`, or of a word of
/// the name; text of several words matches a name with a word starting with each; text with an `@` matches the
/// address only. Words split on anything but letters and digits, and match ignoring diacritics, as the name index's
/// tokenizer does.
public enum ContactMatch {
    public static func matches(_ text: String, name: String, address: String) -> Bool {
        let typed = fold(text.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !typed.isEmpty else { return false }
        let address = address.lowercased()
        if address.hasPrefix(typed) { return true }
        if typed.contains("@") { return false }
        if let at = address.lastIndex(of: "@"), address[address.index(after: at)...].hasPrefix(typed) { return true }
        let typedWords = words(typed)
        let nameWords = words(fold(name))
        return !typedWords.isEmpty && typedWords.allSatisfy { word in nameWords.contains { $0.hasPrefix(word) } }
    }

    private static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    private static func words(_ text: String) -> [String] {
        text.unicodeScalars.split { !CharacterSet.alphanumerics.contains($0) }.map(String.init)
    }
}

/// The phone's own Contacts, for the app to use outside its fake-data mode.
public func liveContacts() -> any ContactsProviding { LiveContacts() }

/// The phone's own Contacts, through the system's contact store. Fetches only the name and email keys, and for a photo
/// only the thumbnail's.
struct LiveContacts: ContactsProviding {
    /// For photos, and kept so that iOS reports changes to Contacts for as long as the app runs. Unsafe only to the
    /// compiler: nothing changes it, and after `changes()` makes it, only `photoReads` reads with it.
    private nonisolated(unsafe) static let store = CNContactStore()
    private static let photoReads = NewestFirstReads(label: "dev.kylejs.pillar.contact-photos")

    var access: ContactsAccess {
        switch CNContactStore.authorizationStatus(for: .contacts) {
        case .notDetermined: .notAsked
        case .authorized: .allowed
        case .limited: .limited
        case .denied, .restricted: .denied
        @unknown default: .denied
        }
    }

    func requestAccess() async -> ContactsAccess {
        _ = try? await CNContactStore().requestAccess(for: .contacts)
        return access
    }

    func people(matching text: String) async -> [RecipientSuggestion] {
        guard access.canRead else { return [] }
        return await Self.offMainCancellably { Self.read(matching: text) }
    }

    /// Runs `work` off the caller's thread, in a task that is cancelled with the caller's: a newer keystroke cancels
    /// the lookup that asked, and the read it started stops then rather than running on (`read(matching:)` checks).
    static func offMainCancellably<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        let task = Task.detached(priority: .userInitiated, operation: work)
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    /// Every contact whose name or address matches `text`, read through the whole of Contacts; it stops with what it
    /// found once its task is cancelled.
    private static func read(matching text: String) -> [RecipientSuggestion] {
        let keys = [CNContactGivenNameKey, CNContactFamilyNameKey, CNContactEmailAddressesKey] as [CNKeyDescriptor]
        var found: [RecipientSuggestion] = []
        try? CNContactStore().enumerateContacts(with: CNContactFetchRequest(keysToFetch: keys)) { contact, stop in
            if Task.isCancelled {
                stop.pointee = true
                return
            }
            let name = [contact.givenName, contact.familyName].filter { !$0.isEmpty }.joined(separator: " ")
            for email in contact.emailAddresses {
                let address = (email.value as String).trimmingCharacters(in: .whitespacesAndNewlines)
                if !address.isEmpty, ContactMatch.matches(text, name: name, address: address) {
                    found.append(RecipientSuggestion(name: name, address: address))
                }
            }
        }
        return found
    }

    func photo(for address: String) async -> Data? {
        // A read while access was never asked would show the prompt.
        guard access.canRead else { return nil }
        return await Self.photoReads.read {
            // The predicate matches a whole address, in any case.
            let contacts = try? Self.store.unifiedContacts(
                matching: CNContact.predicateForContacts(matchingEmailAddress: address),
                keysToFetch: [CNContactThumbnailImageDataKey as CNKeyDescriptor])
            return contacts?.lazy.compactMap(\.thumbnailImageData).first
        }
    }

    func changes() -> AsyncStream<Void> {
        _ = Self.store
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let reader = Task {
                for await _ in NotificationCenter.default.notifications(named: .CNContactStoreDidChange).map({ _ in }) {
                    continuation.yield()
                }
            }
            continuation.onTermination = { _ in reader.cancel() }
        }
    }
}

#if DEBUG
/// Debug builds only: made-up Contacts on example.com, for the fake-data mode and every test, so nothing reads the
/// simulator's real Contacts. `--pillar-fake-contacts=<mode>` picks the fake-data mode's: `not-asked` (the default;
/// the prompt allows), `not-asked-denies` (the prompt denies), `not-asked-company` (the prompt
/// allows, and the fake newsletter's sender is a contact with a photo), `allowed`, `limited` or `denied`.
public final class FakeContacts: ContactsProviding {
    static let argument = "--pillar-fake-contacts="

    public struct Person: Sendable {
        var name: String
        var addresses: [String]
        /// The name of a drawn picture in `FakeContactPhotos`; nil for a contact with no photo.
        var photo: String?

        public init(name: String, addresses: [String], photo: String? = nil) {
            (self.name, self.addresses, self.photo) = (name, addresses, photo)
        }
    }

    /// Maya Chen is also in the fake Gmail's `recipients` mail, so an address in both shows once. Bruno Quill and Ada
    /// Fernsby write its lunch thread, he with a photo and she with none. Rosa Penhale writes from a company with a logo, in
    /// its `companies` mail.
    public static let people = [
        Person(name: "Maya Chen", addresses: ["maya@example.com"], photo: "contact-photo-maya"),
        Person(name: "Maya Okafor", addresses: ["maya.okafor@example.com"]),
        Person(name: "Mayra Lindqvist", addresses: ["mayra@example.com", "mayra.lindqvist@work.example.com"]),
        Person(name: "Theo Brandt", addresses: ["theo@example.com"]),
        Person(name: "Ada Fernsby", addresses: ["ada@example.com"]),
        Person(name: "Bruno Quill", addresses: ["Bruno@Example.com"], photo: "contact-photo-bruno"),
        Person(name: "Rosa Penhale", addresses: ["rosa@tidewell.example"], photo: "contact-photo-maya"),
    ]

    private struct State {
        var access: ContactsAccess
        var people: [Person]
        var requests = 0
        var reads = 0
        var photoReads: [String] = []
        var watchers: [AsyncStream<Void>.Continuation] = []
    }

    private let state: Mutex<State>
    private let answer: ContactsAccess
    private let delay: Duration?

    /// - Parameters:
    ///   - access: where access stands to begin with.
    ///   - answer: what the prompt answers when access was never asked.
    ///   - delay: how long each read takes, for a slow Contacts.
    public init(
        access: ContactsAccess = .notAsked, answer: ContactsAccess = .allowed, people: [Person] = FakeContacts.people,
        delay: Duration? = nil
    ) {
        state = Mutex(State(access: access, people: people))
        self.answer = answer
        self.delay = delay
    }

    /// The fake-data mode's Contacts, from the launch arguments.
    public convenience init(arguments: [String]) {
        let mode = arguments.last { $0.hasPrefix(Self.argument) }?.dropFirst(Self.argument.count)
        switch mode {
        case "not-asked-denies": self.init(answer: .denied)
        case "not-asked-company":
            self.init(people: Self.people + [
                Person(name: "Hollow Lane Gazette", addresses: ["news@gazette.example.com"], photo: "contact-photo-maya"),
            ])
        case "allowed": self.init(access: .allowed)
        case "limited": self.init(access: .limited)
        case "denied": self.init(access: .denied)
        default: self.init()
        }
    }

    public var access: ContactsAccess { state.withLock { $0.access } }
    /// How many times the prompt was shown.
    public var requests: Int { state.withLock { $0.requests } }
    /// How many reads found access to read with.
    public var reads: Int { state.withLock { $0.reads } }
    /// The addresses whose photo was read with access, in order.
    public var photoReads: [String] { state.withLock { $0.photoReads } }

    /// Changes access as iOS Settings does, which tells the app nothing.
    public func setAccess(_ access: ContactsAccess) {
        state.withLock { $0.access = access }
    }

    /// Changes the contacts and says so, as iOS does; or doesn't say so, as when Kyle changes which contacts Pillar may
    /// see in iOS Settings.
    public func change(to people: [Person], notifying: Bool = true) {
        let watchers = state.withLock { state in
            state.people = people
            return notifying ? state.watchers : []
        }
        for watcher in watchers { watcher.yield() }
    }

    public func requestAccess() async -> ContactsAccess {
        state.withLock { state in
            if state.access == .notAsked {
                state.requests += 1
                state.access = answer
            }
            return state.access
        }
    }

    public func people(matching text: String) async -> [RecipientSuggestion] {
        guard state.withLock({ state in
            guard state.access.canRead else { return false }
            state.reads += 1
            return true
        }) else { return [] }
        if let delay { try? await Task.sleep(for: delay) }
        return state.withLock { $0.people }.flatMap { person in
            person.addresses.filter { ContactMatch.matches(text, name: person.name, address: $0) }
                .map { RecipientSuggestion(name: person.name, address: $0) }
        }
    }

    public func photo(for address: String) async -> Data? {
        let name: String? = state.withLock { state in
            guard state.access.canRead else { return nil }
            state.photoReads.append(address)
            return state.people
                .filter { $0.addresses.contains { $0.lowercased() == address.lowercased() } }
                .compactMap(\.photo).first
        }
        if let delay { try? await Task.sleep(for: delay) }
        return name.flatMap { FakeContactPhotos.files[$0] }
    }

    public func changes() -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        state.withLock { $0.watchers.append(continuation) }
        return stream
    }
}
#endif
