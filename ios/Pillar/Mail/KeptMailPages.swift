import PillarStore
import UIKit

/// The web views of the mails read last, kept loaded so that opening one again shows it whole, images and all, at
/// once (decision 0159). A new page can't: it starts a web content process, parses and checks the mail, and
/// draws its text before its images, even with every image on disk.
///
/// A page is kept once its view is gone, which is half a second after the thread starts to close. A mail opened again
/// before that takes the page from the closing thread. It is kept only if every image it asked for arrived, so opening
/// a mail again still retries one that didn't. Sign-out and a memory warning drop every page.
@MainActor
final class KeptMailPages {
    /// What a page shows. A mail whose body or parts changed since matches no kept page.
    struct Key: Equatable {
        // periphery:ignore - read by the synthesised ==
        let messageID: String
        // periphery:ignore - read by the synthesised ==
        let html: String
        // periphery:ignore - read by the synthesised ==
        let parts: [MessagePart]
    }

    /// Each page has a web content process of its own, so few are kept.
    static let limit = 4

    private var pages: [(key: Key, page: MailWebPage)] = []
    /// The pages views show now, so that one in a closing thread can be found.
    private var shown: [(key: Key, page: WeakPage)] = []

    private struct WeakPage {
        weak var page: MailWebPage?
    }

    /// Goes up when the pages are dropped, so a page made before a sign-out can't be kept after it.
    private(set) var generation = 0
    private var memoryWarnings: Task<Void, Never>?

    init() {
        memoryWarnings = Task { [weak self] in
            let warnings = NotificationCenter.default.notifications(
                named: UIApplication.didReceiveMemoryWarningNotification).map { _ in () }
            for await _ in warnings { self?.pages = [] }
        }
    }

    deinit { memoryWarnings?.cancel() }

    #if DEBUG
    var messageIDs: [String] { pages.map(\.key.messageID) }
    #endif

    /// A view shows `page` now. `owner` is the view's coordinator, the only one that can hand the page back.
    func show(_ page: MailWebPage, for key: Key, owner: AnyObject) {
        page.owner = owner
        shown.removeAll { $0.page.page == nil || $0.page.page === page }
        shown.append((key, WeakPage(page: page)))
    }

    /// The page for `key`, which the caller now owns, or nil: the one kept, or the one in a thread that is closing.
    func take(_ key: Key) -> MailWebPage? {
        guard let index = pages.firstIndex(where: { $0.key == key }) else {
            let closing = shown.lazy.filter { $0.key == key }.compactMap(\.page.page)
                .first { $0.isComplete && Self.isClosing($0.webView) }
            // At once, not when the new view calls `show`: the closing one may go before that, and must not keep it.
            closing?.owner = nil
            shown.removeAll { $0.page.page === closing }
            return closing
        }
        let page = pages.remove(at: index).page
        page.endKeeping()
        return page
    }

    /// Keeps `page`, whose view is gone, dropping the one kept longest if there are too many. `generation` is the one
    /// from when `owner` got the page. Does nothing if another view has taken the page from `owner` since.
    func keep(_ page: MailWebPage, for key: Key, owner: AnyObject, generation: Int) {
        guard page.owner === owner else { return }
        shown.removeAll { $0.page.page == nil || $0.page.page === page }
        guard generation == self.generation, page.isComplete else { return }
        pages.removeAll { $0.key == key }
        pages.append((key, page))
        if pages.count > Self.limit { pages.removeFirst() }
        page.beginKeeping { [weak self, weak page] in self?.pages.removeAll { $0.page === page } }
    }

    /// Sign-out: no page of the account's mail outlives it.
    func removeAll() {
        generation += 1
        pages = []
        shown = []
    }

    /// Whether `view` is in a screen its navigation controller has popped, and is still sliding away.
    private static func isClosing(_ view: UIView) -> Bool {
        var screens: [UIViewController] = []
        var responder = view.next
        while let current = responder {
            if let navigation = current as? UINavigationController {
                return !screens.contains(where: navigation.viewControllers.contains)
            }
            if let screen = current as? UIViewController { screens.append(screen) }
            responder = current.next
        }
        return false
    }
}
