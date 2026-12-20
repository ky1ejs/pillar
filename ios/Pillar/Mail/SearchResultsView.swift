import PillarStore
import SwiftUI

/// Accessibility identifiers of the search field and results, which the UI tests find them by.
enum SearchID {
    static let field = "search-field"
    static let clear = "search-clear"
    static let cancel = "search-cancel"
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

/// The search field above the inbox. What it does is `SearchModel`'s; this only shows it.
struct SearchField: View {
    @Bindable var search: SearchModel
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField("Search", text: $search.text)
                    .focused($focused)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                    .accessibilityIdentifier(SearchID.field)
                    // Black in a bug report's screenshot: what is searched for is as private as the mail.
                    .redactedMail()
                if !search.text.isEmpty {
                    Button {
                        search.text = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Clear")
                    .accessibilityIdentifier(SearchID.clear)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 7)
            .background(.quaternary, in: .rect(cornerRadius: 10))
            if search.isActive {
                Button("Cancel") {
                    focused = false
                    search.end()
                }
                .accessibilityIdentifier(SearchID.cancel)
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(.bar)
        .onChange(of: focused) { search.setEditing(focused) }
    }
}

/// The threads a search found, as inbox rows, newest first, under the All Mail switch. With All Mail on, a small
/// spinner beside the switch shows while Gmail is asked, and a line under it says when the results are from this
/// iPhone only. When Gmail has more, the last row loads its next page (decision 0070).
struct SearchResultsView: View {
    @Bindable var search: SearchModel

    var body: some View {
        VStack(spacing: 0) {
            Toggle(isOn: $search.allMail) {
                HStack(spacing: 8) {
                    Text("All Mail")
                    if search.gmailState == .asking, !search.results.isEmpty {
                        ProgressView()
                            .controlSize(.small)
                            .accessibilityLabel("Searching Gmail")
                            .accessibilityIdentifier(SearchID.askingGmail)
                    }
                }
            }
            .accessibilityIdentifier(SearchID.allMail)
            .padding(.horizontal)
            .padding(.vertical, 8)
            if search.gmailState == .unavailable {
                Label("Gmail can't be searched right now. These results are from this iPhone only.",
                      systemImage: "iphone")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal)
                    .padding(.bottom, 8)
                    .accessibilityIdentifier(SearchID.phoneOnly)
            }
            Divider()
            results
        }
    }

    /// The rows, with the placeholder centred in the space under the switch.
    private var results: some View {
        List {
            ForEach(search.results) { thread in
                // Opened from search: a thread out of the inbox is fetched or refreshed from Gmail (decision 0070).
                NavigationLink(value: ThreadRoute(threadID: thread.id, fromSearch: true)) {
                    // Black in a bug report's screenshot: senders, subject and snippet are mail.
                    InboxRow(thread: thread).redactedMail()
                }
                .accessibilityIdentifier(SearchID.row(thread.id))
            }
            if search.offersMoreFromGmail {
                loadMore
            }
        }
        .listStyle(.plain)
        .scrollDismissesKeyboard(.immediately)
        .accessibilityIdentifier(SearchID.results)
        .overlay { placeholder.allowsHitTesting(false) }
    }

    /// The row that asks Gmail for its next page. It shows no mail.
    private var loadMore: some View {
        Button {
            search.loadMoreFromGmail()
        } label: {
            HStack(spacing: 8) {
                Text(search.loadingMoreFailed ? "Couldn't load more from Gmail. Try Again" : "Load More from Gmail")
                if search.isLoadingMore {
                    ProgressView()
                        .controlSize(.small)
                }
            }
            .frame(maxWidth: .infinity)
        }
        .disabled(search.isLoadingMore)
        .accessibilityIdentifier(SearchID.loadMore)
    }

    /// What shows in place of rows when there are none. It never repeats the search text, which is mail-adjacent.
    @ViewBuilder private var placeholder: some View {
        switch search.phase {
        case .inbox, .results:
            EmptyView()
        case .searching:
            ProgressView()
                .accessibilityIdentifier(SearchID.searching)
        case .noResults:
            ContentUnavailableView(
                "No Results", systemImage: "magnifyingglass",
                description: Text(search.allMail
                    ? (search.gmailState == .answered ? "Nothing in your mail matches."
                        : "Nothing in the mail on this iPhone matches.")
                    : "Nothing in the inbox matches. Turn on All Mail to look through archived mail too."))
                .accessibilityIdentifier(SearchID.noResults)
        case .failed:
            ContentUnavailableView(
                "Search Failed", systemImage: "exclamationmark.triangle",
                description: Text("The mail on this iPhone couldn't be searched."))
                .accessibilityIdentifier(SearchID.failed)
        }
    }
}
