/// Where a tapped inbox row leads: the thread with this id (FR-18).
public struct ThreadRoute: Hashable, Sendable {
    public let threadID: String
    /// Opened from search results: a thread out of the inbox is fetched from Gmail, or refreshed, as it opens
    /// (decision 0070).
    public let fromSearch: Bool

    public init(threadID: String, fromSearch: Bool = false) {
        self.threadID = threadID
        self.fromSearch = fromSearch
    }
}
