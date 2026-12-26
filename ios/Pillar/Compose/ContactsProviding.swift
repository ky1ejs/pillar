import Contacts
import Foundation
import PillarStore
#if DEBUG
import Synchronization
#endif

/// Where Contacts access stands for compose's suggestions (PILLAR-207, decision 0105). Restricted access, which a
/// device policy sets, counts as denied: neither can be asked again from the app.
enum ContactsAccess: Sendable, Equatable {
    /// Never asked: compose offers a "Suggest from Contacts" row, and only a tap on it asks.
    case notAsked
    case allowed
    /// Allowed for the contacts Kyle picked in the system prompt.
    case limited
    case denied

    /// Whether contacts can be read: fully or for a limited set.
    var canRead: Bool { self == .allowed || self == .limited }
}

/// The phone's Contacts, as compose's suggestions use them: the access state, a request for access, and the people
/// whose name or address matches typed text, one result per address. Read on the phone only, at lookup time, and
/// never kept: nothing read here is written anywhere until Kyle picks an address. The app's launch picks the live
/// type or, in Debug builds' fake-data mode and in every test, `FakeContacts` (`AppEnvironment.makeMail`).
protocol ContactsProviding: Sendable {
    var access: ContactsAccess { get }
    /// Shows the system prompt when access was never asked, and answers the access that follows.
    func requestAccess() async -> ContactsAccess
    /// The people matching `text` as stored mail's people match (`ContactMatch`), one per address, in no set order;
    /// none unless access allows reading. Never on the caller's thread.
    func people(matching text: String) async -> [RecipientSuggestion]
}

/// The match rule of stored mail's lookup (`RecipientLookup` in PillarStore, decision 0102), for a contact: the
/// typed text, trimmed and ignoring case, is a prefix of the address, of its domain after the `@`, or of a word of
/// the name; text of several words matches a name with a word starting with each; text with an `@` matches the
/// address only. Words split on anything but letters and digits, and match ignoring diacritics, as the name index's
/// tokenizer does.
enum ContactMatch {
    static func matches(_ text: String, name: String, address: String) -> Bool {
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

/// The phone's own Contacts, through the system's contact store. Fetches only the name and email keys.
struct LiveContacts: ContactsProviding {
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
        return await Task.detached(priority: .userInitiated) { Self.read(matching: text) }.value
    }

    private static func read(matching text: String) -> [RecipientSuggestion] {
        let keys = [CNContactGivenNameKey, CNContactFamilyNameKey, CNContactEmailAddressesKey] as [CNKeyDescriptor]
        var found: [RecipientSuggestion] = []
        try? CNContactStore().enumerateContacts(with: CNContactFetchRequest(keysToFetch: keys)) { contact, _ in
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
}

#if DEBUG
/// Debug builds only: made-up Contacts on example.com, for the fake-data mode and every test, so nothing reads the
/// simulator's real Contacts. `--pillar-fake-contacts=<mode>` picks the fake-data mode's: `not-asked` (the default;
/// the prompt allows), `not-asked-denies` (the prompt denies), `allowed`, `limited` or `denied`.
final class FakeContacts: ContactsProviding {
    static let argument = "--pillar-fake-contacts="

    struct Person: Sendable {
        var name: String
        var addresses: [String]
    }

    /// Maya Chen is also in the fake Gmail's `recipients` mail, so an address in both shows once.
    static let people = [
        Person(name: "Maya Chen", addresses: ["maya@example.com"]),
        Person(name: "Maya Okafor", addresses: ["maya.okafor@example.com"]),
        Person(name: "Mayra Lindqvist", addresses: ["mayra@example.com", "mayra.lindqvist@work.example.com"]),
        Person(name: "Theo Brandt", addresses: ["theo@example.com"]),
    ]

    private struct State {
        var access: ContactsAccess
        var requests = 0
        var reads = 0
    }

    private let state: Mutex<State>
    private let answer: ContactsAccess
    private let people: [Person]
    private let delay: Duration?

    /// - Parameters:
    ///   - access: where access stands to begin with.
    ///   - answer: what the prompt answers when access was never asked.
    ///   - delay: how long each read takes, for a slow Contacts.
    init(access: ContactsAccess = .notAsked, answer: ContactsAccess = .allowed, people: [Person] = FakeContacts.people,
         delay: Duration? = nil) {
        state = Mutex(State(access: access))
        self.answer = answer
        self.people = people
        self.delay = delay
    }

    /// The fake-data mode's Contacts, from the launch arguments.
    @MainActor convenience init(arguments: [String]) {
        switch AppEnvironment.value(of: Self.argument, in: arguments) {
        case "not-asked-denies": self.init(answer: .denied)
        case "allowed": self.init(access: .allowed)
        case "limited": self.init(access: .limited)
        case "denied": self.init(access: .denied)
        default: self.init()
        }
    }

    var access: ContactsAccess { state.withLock { $0.access } }
    /// How many times the prompt was shown.
    var requests: Int { state.withLock { $0.requests } }
    /// How many reads found access to read with.
    var reads: Int { state.withLock { $0.reads } }

    func requestAccess() async -> ContactsAccess {
        state.withLock { state in
            if state.access == .notAsked {
                state.requests += 1
                state.access = answer
            }
            return state.access
        }
    }

    func people(matching text: String) async -> [RecipientSuggestion] {
        guard state.withLock({ state in
            guard state.access.canRead else { return false }
            state.reads += 1
            return true
        }) else { return [] }
        if let delay { try? await Task.sleep(for: delay) }
        return people.flatMap { person in
            person.addresses.filter { ContactMatch.matches(text, name: person.name, address: $0) }
                .map { RecipientSuggestion(name: person.name, address: $0) }
        }
    }
}
#endif
