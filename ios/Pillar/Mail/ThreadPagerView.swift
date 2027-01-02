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
    @State private var pages: [String]
    @State private var position: ScrollPosition
    /// The thread the reader is on: the one the bar acts on. It changes only when a scroll the reader made comes to
    /// rest, so a drag taken back changes nothing.
    @State private var settled: String
    /// The index of the page on screen, from the scroll view's own geometry.
    @State private var shown = 0
    @State private var isIdle = true
    /// Whether the scroll view has moved since it last rested. It can report coming to rest without having moved.
    @State private var moved = false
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
        _position = State(initialValue: ScrollPosition(id: route.threadID))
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
            .background(FirstPageSwipesBack { dismiss() })
        }
        .scrollTargetBehavior(.paging)
        .scrollPosition($position)
        .scrollIndicators(.hidden)
        .navigationBarTitleDisplayMode(.inline)
        .onScrollPhaseChange { _, phase in
            isIdle = phase == .idle
            if !isIdle {
                moved = true
            } else if moved {
                moved = false
                settle()
            } else {
                holdPlace()
            }
        }
        // The lazy stack doesn't always hold its place when the list changes or a sheet closes, and can open short of
        // the thread asked for. A page that moved without a scroll is put back.
        .onScrollGeometryChange(for: Int.self) { geometry in
            let width = geometry.containerSize.width
            return width > 0 ? Int((geometry.contentOffset.x / width).rounded()) : 0
        } action: { _, page in
            shown = page
            if isIdle { holdPlace() }
        }
        .onChange(of: pages) { position.scrollTo(id: settled) }
        .onChange(of: threads.map(\.id)) { _, live in
            pages = Self.pages(previous: pages, live: live, current: settled)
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
        guard pages.indices.contains(shown) else { return }
        settled = pages[shown]
        visited.insert(settled)
    }

    private func holdPlace() {
        if pages.indices.contains(shown), pages[shown] != settled { position.scrollTo(id: settled) }
    }

    /// `id` was archived or trashed. Its page goes in the same update that shows the next one, with no scroll between:
    /// a page removed while the pager scrolls past it leaves the pager one thread too far down.
    private func leave(_ id: String) {
        guard let index = pages.firstIndex(of: id), index + 1 < pages.count else { return dismiss() }
        settled = pages[index + 1]
        visited.insert(settled)
        pages.remove(at: index)
        position.scrollTo(id: settled)
    }
}
