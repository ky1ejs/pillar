/// The accessibility identifiers of the search results, as the UI tests look for them. Written out, not read from
/// `SearchResultsView`, whose own are internal to the module, so a changed one fails the tests that look for it.
enum SearchID {
    static let allMail = "search-all-mail"
    static let results = "search-results"
    static let searching = "search-searching"
    static let noResults = "search-no-results"
    static let failed = "search-failed"
    static let askingGmail = "search-asking-gmail"
    static let phoneOnly = "search-phone-only"
    static let loadMore = "search-load-more"
    static func row(_ threadID: String) -> String { "search-row-\(threadID)" }
}
