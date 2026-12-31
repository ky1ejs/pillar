import MailFeature
import PillarStore
import PillarSync
import PillarUI
import SwiftUI

/// The open thread and, a swipe to either side, its neighbours in the list it was opened from. Archive and Trash move
/// on to the thread below, and back to the list after the last one (decision 0188).
struct ThreadPagerView: View {
    let mail: MailModel
    let route: ThreadRoute
    /// The list's threads, as they are now.
    let list: () -> [InboxThread]
    var onReply: ((Draft.Kind, ThreadMessage) -> Void)?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pages: [String]
    @State private var current: String?
    /// The thread the pager came to rest on. `current` changes as a drag passes halfway, which the reader can still
    /// take back, so what counts as on screen waits for the scroll to stop.
    @State private var settled: String?
    /// The threads that have been on screen. Only these show their mail: a neighbour nobody opened must not load its
    /// remote images or be marked read.
    @State private var visited: Set<String>

    init(mail: MailModel, route: ThreadRoute, list: @escaping () -> [InboxThread],
         onReply: ((Draft.Kind, ThreadMessage) -> Void)? = nil) {
        self.mail = mail
        self.route = route
        self.list = list
        self.onReply = onReply
        _pages = State(initialValue: Self.pages(previous: [], live: list().map(\.id), current: route.threadID))
        _current = State(initialValue: route.threadID)
        _settled = State(initialValue: route.threadID)
        _visited = State(initialValue: [route.threadID])
    }

    /// The list's threads, with the open one kept in its place when it has left the list, as a snoozed one does.
    static func pages(previous: [String], live: [String], current: String) -> [String] {
        guard !live.contains(current) else { return live }
        // Before the thread that was below it, so that one is still next; else after the one that was above.
        let was = previous.firstIndex(of: current) ?? 0
        let below = previous.dropFirst(was + 1).lazy.compactMap { live.firstIndex(of: $0) }.first
        let above = previous.prefix(was).reversed().lazy.compactMap { live.firstIndex(of: $0) }.first
        var pages = live
        pages.insert(current, at: below ?? above.map { $0 + 1 } ?? 0)
        return pages
    }

    var body: some View {
        let threads = list()
        let subjects = Dictionary(threads.map { ($0.id, $0.subject) }, uniquingKeysWith: { first, _ in first })
        ScrollView(.horizontal) {
            LazyHStack(spacing: 0) {
                ForEach(pages, id: \.self) { id in
                    page(id, subject: subjects[id] ?? "")
                        .containerRelativeFrame(.horizontal)
                }
            }
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.paging)
        .scrollPosition(id: $current)
        .scrollIndicators(.hidden)
        .navigationBarTitleDisplayMode(.inline)
        .onScrollPhaseChange { _, phase in
            if phase == .idle { settle() }
        }
        .onChange(of: threads.map(\.id)) { _, live in
            pages = Self.pages(previous: pages, live: live, current: current ?? route.threadID)
        }
    }

    @ViewBuilder private func page(_ id: String, subject: String) -> some View {
        if visited.contains(id) {
            ThreadView(
                model: mail.thread(for: ThreadRoute(threadID: id, fromSearch: route.fromSearch)),
                isCurrent: id == settled, remoteImageCache: mail.remoteImageCache, onReply: onReply,
                onLeave: { leave(id) })
        } else {
            ScrollView {
                Text(subject.isEmpty ? "(no subject)" : subject)
                    .font(.title2.bold())
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
                    .redactedMail()
            }
        }
    }

    private func settle() {
        guard let current else { return }
        visited.insert(current)
        settled = current
    }

    /// `id` was archived or trashed.
    private func leave(_ id: String) {
        guard let index = pages.firstIndex(of: id), index + 1 < pages.count else { return dismiss() }
        let next = pages[index + 1]
        visited.insert(next)
        withAnimation(reduceMotion ? nil : .default) {
            current = next
        } completion: {
            settle()
            pages.removeAll { $0 == id && !list().map(\.id).contains($0) }
        }
    }
}
