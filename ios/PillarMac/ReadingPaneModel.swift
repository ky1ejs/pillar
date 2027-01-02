import MailFeature
import PillarStore
import SwiftUI

/// The conversation the reading pane shows, which follows the list's selection, and how far it is scrolled.
@MainActor @Observable
final class ReadingPaneModel {
    /// How long a conversation stays selected before it opens (decision 0199). A held arrow key goes on to the next one
    /// sooner, every 83 ms as macOS comes, and so do quick presses of it: what they pass isn't loaded or marked read.
    private static let rest = Duration.milliseconds(200)

    /// What is open. It stays while the next one selected waits to open, so the pane doesn't go blank between them.
    private(set) var thread: ThreadModel?
    var position = ScrollPosition(edge: .top)
    /// Where the pane is scrolled to, which says how far a page is.
    @ObservationIgnored var geometry: ScrollGeometry?
    private let mail: MailModel
    private let waitToOpen: () async throws -> Void

    /// `waitToOpen` stands in for the wait in tests.
    init(mail: MailModel, waitToOpen: @escaping () async throws -> Void = { try await Task.sleep(for: rest) }) {
        self.mail = mail
        self.waitToOpen = waitToOpen
    }

    /// Opens the one conversation selected, once it has stayed selected. The next change of the selection cancels this.
    func follow(_ selection: Set<InboxThread.ID>) async {
        guard let id = selection.first, selection.count == 1 else {
            thread = nil
            return
        }
        guard thread?.threadID != id else { return }
        do { try await waitToOpen() } catch { return }
        if !Task.isCancelled { open(ThreadRoute(threadID: id)) }
    }

    func open(_ route: ThreadRoute) {
        thread = mail.thread(for: route)
        position = ScrollPosition(edge: .top)
        geometry = nil
    }

    /// Scrolls the conversation as `press` asks, as Apple Mail does: Space a page down and Shift-Space a page up. With
    /// `all`, also Page Down, Page Up, Home and End, which in the list are the list's own.
    func scroll(_ press: KeyPress, all: Bool = false) -> KeyPress.Result {
        guard thread != nil, let geometry else { return .ignored }
        let top = -geometry.contentInsets.top
        let bottom = max(top, geometry.contentSize.height + geometry.contentInsets.bottom - geometry.containerSize.height)
        // A little of the last page stays in view.
        let page = max(40, geometry.visibleRect.height - 40)
        let target: CGFloat
        switch press.key {
        case .space where press.modifiers == .shift: target = geometry.contentOffset.y - page
        case .space where press.modifiers.isEmpty: target = geometry.contentOffset.y + page
        case .pageDown where all: target = geometry.contentOffset.y + page
        case .pageUp where all: target = geometry.contentOffset.y - page
        case .home where all: target = top
        case .end where all: target = bottom
        default: return .ignored
        }
        position.scrollTo(y: min(max(target, top), bottom))
        return .handled
    }
}
