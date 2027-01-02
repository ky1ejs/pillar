import MailFeature
import MailWeb
import PillarStore
import PillarSync
import SwiftUI
import Testing
import UIKit
import WebKit
@testable import Pillar

/// The pages of the mails read last, kept so that opening one again shows its images at once (decision
/// 0162). Fixture markup only, with images served inside this process.
@MainActor
struct KeptMailPagesTests {
    private static let html = """
        <!DOCTYPE html><body style="margin:0"><p id="t">Hello</p>
        <img id="logo" src="https://www.example.com/logo.png" width="300" height="200"></body>
        """

    private func key(_ id: String, html: String = html) -> KeptMailPages.Key {
        KeptMailPages.Key(messageID: id, html: html, parts: [])
    }

    private func loadedPage(_ html: String = html, fetcher: OneImage = OneImage()) async throws -> MailWebPage {
        let page = MailWebPage(open: { _ in }, trackers: TrackerHosts([]), fetcher: fetcher)
        try await page.load(html)
        _ = await waitUntil { page.height != nil }
        return page
    }

    /// Keeps `page` as a view that showed it since `generation` does when it goes.
    private func close(_ page: MailWebPage, _ key: KeptMailPages.Key, in kept: KeptMailPages, since generation: Int = 0) {
        let owner = NSObject()
        kept.show(page, for: key, owner: owner)
        kept.keep(page, for: key, owner: owner, generation: generation)
    }

    @Test func aKeptPageComesBackOnceAsItWas() async throws {
        let kept = KeptMailPages()
        let page = try await loadedPage()
        close(page, key("a"), in: kept)
        #expect(kept.take(key("b")) == nil)
        #expect(kept.take(key("a", html: "<p>Changed</p>")) == nil)
        // A mail's font can follow the system text size, which its height was measured at.
        let larger = KeptMailPages.Key(messageID: "a", html: Self.html, parts: [], textSize: .accessibilityLarge)
        #expect(kept.take(larger) == nil)
        let back = try #require(kept.take(key("a")))
        #expect(back === page)
        #expect(back.height != nil)
        #expect(try await back.size(of: "logo") == "300x200")
        #expect(kept.take(key("a")) == nil)
    }

    @Test func onlyTheNewestPagesAreKept() async throws {
        let kept = KeptMailPages()
        for id in 0...KeptMailPages.limit {
            close(try await loadedPage("<p>Hello</p>"), key("\(id)"), in: kept)
        }
        #expect(kept.messageIDs == (1...KeptMailPages.limit).map(String.init))
    }

    /// A mail opened offline asks for its image again the next time.
    @Test func aPageMissingAnImageIsNotKept() async throws {
        let kept = KeptMailPages()
        let page = try await loadedPage(fetcher: OneImage(offline: true))
        #expect(!page.isComplete)
        close(page, key("a"), in: kept)
        #expect(kept.messageIDs.isEmpty)
    }

    /// The same for an image in the mail's own parts that Gmail couldn't be reached for.
    @Test func aPageMissingAnInlineImageIsNotKept() async throws {
        let images = MailImages(messageID: InlineFixture.messageID, parts: InlineFixture.parts,
                                cache: CountingCache(remote: [:]))
        let page = MailWebPage(open: { _ in }, images: images)
        try await page.load(InlineFixture.html)
        #expect(await waitUntil { page.height != nil })
        #expect(!page.isComplete)
    }

    /// Only the view that has the page now can hand it back.
    @Test func aPageAnotherViewTookIsNotKeptByTheFirst() async throws {
        let kept = KeptMailPages()
        let page = try await loadedPage()
        let first = NSObject(), second = NSObject()
        kept.show(page, for: key("a"), owner: first)
        kept.show(page, for: key("a"), owner: second)
        kept.keep(page, for: key("a"), owner: first, generation: kept.generation)
        #expect(kept.messageIDs.isEmpty)
        // On screen in a thread that isn't closing, it can't be taken either.
        #expect(kept.take(key("a")) == nil)
        kept.keep(page, for: key("a"), owner: second, generation: kept.generation)
        #expect(kept.messageIDs == ["a"])
    }

    /// The closing thread's view can go after its page is taken and before the new view shows it. The page isn't kept
    /// then, so it still loads again if its content process ends.
    @Test func aPageTakenFromAClosingThreadIsNotKeptWhenItsOldViewGoes() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        let navigation = UINavigationController(rootViewController: UIViewController())
        window.rootViewController = navigation
        window.isHidden = false
        let kept = KeptMailPages()
        let page = try await loadedPage()
        let thread = UIViewController()
        thread.view.addSubview(page.webView)
        navigation.pushViewController(thread, animated: false)
        #expect(await waitUntil { page.webView.window != nil && navigation.transitionCoordinator == nil })
        let first = NSObject(), second = NSObject()
        kept.show(page, for: key("a"), owner: first)
        navigation.popViewController(animated: true)

        #expect(kept.take(key("a")) === page)
        #expect(kept.take(key("a")) == nil)
        kept.keep(page, for: key("a"), owner: first, generation: kept.generation)
        #expect(kept.messageIDs.isEmpty)
        kept.show(page, for: key("a"), owner: second)
        var reloads: [Bool] = []
        page.onContentProcessEnd = { reloads.append($0) }
        page.webViewWebContentProcessDidTerminate(page.webView)
        #expect(reloads == [true])
    }

    /// Sign-out as the app runs it, through the hook that making the pages for a mail model installs.
    @Test func erasingTheMailDropsThePages() async throws {
        let mail = MailModel(store: try MailStore.inMemory(), syncer: ScriptedSyncer())
        let kept = KeptMailPages(mail: mail)
        close(try await loadedPage(), key("a"), in: kept)
        #expect(kept.messageIDs == ["a"])
        try await mail.eraseAll()
        #expect(kept.messageIDs.isEmpty)
    }

    @Test func signOutDropsThePagesAndTheOneStillShown() async throws {
        let kept = KeptMailPages()
        let shownSince = kept.generation
        close(try await loadedPage(), key("a"), in: kept, since: shownSince)
        kept.removeAll()
        #expect(kept.messageIDs.isEmpty)
        close(try await loadedPage(), key("b"), in: kept, since: shownSince)
        #expect(kept.messageIDs.isEmpty)
    }

    @Test func aMemoryWarningDropsThePages() async throws {
        let kept = KeptMailPages()
        close(try await loadedPage(), key("a"), in: kept)
        #expect(kept.messageIDs == ["a"])
        NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        #expect(await waitUntil { kept.messageIDs.isEmpty })
    }

    /// iOS ends the content process of a page nobody sees: it is dropped, not loaded again.
    @Test func aKeptPageWhoseProcessEndsIsDropped() async throws {
        let kept = KeptMailPages()
        let page = try await loadedPage()
        var reloads = 0
        page.onContentProcessEnd = { _ in reloads += 1 }
        close(page, key("a"), in: kept)
        page.webViewWebContentProcessDidTerminate(page.webView)
        #expect(kept.messageIDs.isEmpty)
        #expect(reloads == 0)
    }

    /// The thread pushed, popped and pushed again, as in the inbox. The mail has its height and its image
    /// at once, whether the first thread is long gone (nil) or was popped so many milliseconds ago and still closing.
    @Test(arguments: [nil, 150, 300, 450] as [Int?])
    func openingAMailAgainShowsItsImageAtOnce(after milliseconds: Int?) async throws {
        let kept = KeptMailPages()
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let folder = FileManager.default.temporaryDirectory.appending(path: "RemoteImages-\(UUID())")
        defer {
            window.isHidden = true
            window.rootViewController = nil
            try? FileManager.default.removeItem(at: folder)
        }
        // On disk already, so nothing here reaches a network.
        let cache = RemoteImageCache(folder: folder)
        let image = OneImage.red
        try await cache.store(image, mimeType: "image/png", at: URL(string: "https://www.example.com/logo.png")!,
                              generation: cache.generation)
        let navigation = Navigation()
        window.rootViewController = UIHostingController(
            rootView: Inbox(navigation: navigation, html: Self.html, cache: cache, kept: kept))
        window.isHidden = false

        navigation.path = [1]
        #expect(await waitUntil { Self.webView(in: window).map(Self.showsRed) == true }, "The first open shows no image")
        let first = try #require(Self.webView(in: window))
        // The push must be over: UIKit drops a pop's animation inside another.
        try await Task.sleep(for: .seconds(1))
        navigation.path = []
        if let milliseconds {
            try await Task.sleep(for: .milliseconds(milliseconds))
        } else {
            #expect(await waitUntil { kept.messageIDs == ["m-1"] }, "The popped page wasn't kept")
        }

        navigation.path = [1]
        // The closing thread's web view may still be there, so wait for the new thread's.
        var opened: WKWebView?
        let deadline = ContinuousClock.now + .seconds(30)
        while opened == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(2))
            opened = Self.webViews(in: window).first { Self.isOnTop($0) }
        }
        let second = try #require(opened)
        #expect(second === first)
        #expect(second.bounds.height > 200, "The reopened mail isn't at its height")
        // A page taken from a closing thread is drawn a frame or two after its move. Building one takes over 700 ms here.
        let opening = ContinuousClock.now
        while !Self.showsRed(second), ContinuousClock.now - opening < .milliseconds(250) {
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(Self.showsRed(second), "The reopened mail shows no image at once")
        // The first thread's view goes in the meantime, and takes nothing with it.
        try await Task.sleep(for: .seconds(1))
        #expect(second.window != nil && Self.showsRed(second), "The reopened mail lost its page")
        // It goes back when its new view closes.
        navigation.path = []
        #expect(await waitUntil { kept.messageIDs == ["m-1"] })
    }

    @Observable @MainActor
    final class Navigation {
        var path: [Int] = []
    }

    private struct Inbox: View {
        @Bindable var navigation: Navigation
        let html: String
        let cache: RemoteImageCache
        let kept: KeptMailPages

        var body: some View {
            NavigationStack(path: $navigation.path) {
                Text("Inbox").navigationDestination(for: Int.self) { id in
                    ScrollView {
                        LazyVStack {
                            MailWebView(html: html, accessibilityID: "m-\(id)", remoteImageCache: cache) { EmptyView() }
                        }
                    }
                }
            }
            .environment(\.keptMailPages, kept)
        }
    }

    private static func webView(in view: UIView) -> WKWebView? { webViews(in: view).first }

    private static func webViews(in view: UIView) -> [WKWebView] {
        (view as? WKWebView).map { [$0] } ?? view.subviews.flatMap(webViews)
    }

    /// Whether `view` is in the screen its navigation controller shows, not one it has popped.
    private static func isOnTop(_ view: UIView) -> Bool {
        var screens: [UIViewController] = []
        var responder = view.next
        while let current = responder {
            if let navigation = current as? UINavigationController {
                return navigation.viewControllers.count > 1 && navigation.topViewController.map(screens.contains) == true
            }
            if let screen = current as? UIViewController { screens.append(screen) }
            responder = current.next
        }
        return false
    }

    /// Whether the middle of the fixture's image is drawn red on screen now.
    private static func showsRed(_ view: WKWebView) -> Bool {
        guard view.bounds.height > 200 else { return false }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let shot = UIGraphicsImageRenderer(bounds: view.bounds, format: format).image { _ in
            view.drawHierarchy(in: view.bounds, afterScreenUpdates: false)
        }
        var pixel: [UInt8] = [0, 0, 0, 0]
        guard let image = shot.cgImage, let context = CGContext(
            data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return false }
        // The image is at the left, under one line of text: this point is well inside it.
        context.draw(image, in: CGRect(x: -100, y: -(image.height - 150), width: image.width, height: image.height))
        return pixel[0] > 200 && pixel[1] < 80 && pixel[2] < 80
    }
}

/// Serves one 300 by 200 red PNG for every image, or fails as with no connection.
private final class OneImage: RemoteImageFetching {
    static let red: Data = {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: 300, height: 200), format: format).pngData { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 300, height: 200))
        }
    }()
    private let offline: Bool

    init(offline: Bool = false) { self.offline = offline }

    func image(at url: URL, trackers: TrackerHosts,
               receive: @MainActor @Sendable (RemoteImagePart) throws -> Void) async throws
        -> (data: Data, mimeType: String) {
        if offline { throw URLError(.notConnectedToInternet) }
        let bytes = Self.red
        try await receive(.response(mimeType: "image/png", expectedLength: bytes.count))
        try await receive(.data(bytes))
        return (bytes, "image/png")
    }
}
