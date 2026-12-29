import PillarAvatars
import PillarStore
import PillarSync
import SwiftUI
import Testing
import UIKit
@testable import Pillar

/// The avatar in a row and in a message's header under the accessibility settings: the largest text size with each
/// appearance, and what VoiceOver reads.
@MainActor
struct AvatarAccessibilityTests {
    private static let ada = EmailAddress(name: "Ada Fernsby", address: "ada@example.com")
    private static let bruno = EmailAddress(name: "Bruno Quill", address: "bruno@example.com")
    private static let sam = EmailAddress(name: "Sam Tester", address: "sam@example.com")
    private static let date = Date(timeIntervalSince1970: 1_734_000_000)

    /// The settings that change how the system draws the app, beside the text size.
    enum Setting: CaseIterable { case none, increaseContrast, reduceTransparency }

    // MARK: The largest text

    /// At the largest text size the row keeps the lines it had before it had an avatar, so it is as tall, and nothing is
    /// drawn around the avatar's circle, where text that reached it would be.
    @Test(arguments: [ColorScheme.light, .dark], Setting.allCases)
    func aRowKeepsItsLinesClearOfTheAvatar(scheme: ColorScheme, setting: Setting) throws {
        var thread = Self.thread
        thread.snippet = String(repeating: "Count me in. ", count: 10)
        let row = try pixels(of: InboxRow(thread: thread), scheme, setting)
        let plain = try pixels(of: RowWithoutAvatar(thread: thread), scheme, setting)
        try check(row, avatarOf: Self.bruno, isAsTallAs: plain, "row-\(scheme)-\(setting)")
    }

    /// The same for a message's header, against its own text at the width it has beside the avatar.
    @Test(arguments: [ColorScheme.light, .dark], Setting.allCases)
    func aHeaderKeepsItsLinesClearOfTheAvatar(scheme: ColorScheme, setting: Setting) throws {
        let header = MessageHeader(message: Self.message)
        try check(
            pixels(of: header, scheme, setting), avatarOf: Self.bruno,
            isAsTallAs: pixels(of: header.lines, scheme, setting, width: 350 - AvatarView.size - 12),
            "header-\(scheme)-\(setting)")
    }

    private func check(_ drawn: Pixels, avatarOf sender: EmailAddress, isAsTallAs text: Pixels, _ name: String) throws {
        Attachment.record(try #require(drawn.image.pngData()), named: "\(name).png")
        let circle = try #require(drawn.bounds(DrawnInitials(sender: sender).color), "\(name): no avatar")
        let around = drawn.drawn(in: circle.insetBy(dx: -4, dy: -4), outside: circle)
        let values = """
            \(name): \(drawn.image.size) with the avatar, \(text.image.size) without, circle \(circle), \
            \(around) pixels drawn around it
            """
        #expect(abs(circle.width - AvatarView.size) <= 1 && abs(circle.height - AvatarView.size) <= 1, "\(values)")
        #expect(drawn.image.size.height == text.image.size.height, "\(values)")
        #expect(around == 0, "\(values)")
        // The check can tell: there is text further away.
        #expect(drawn.drawn(in: CGRect(origin: .zero, size: drawn.image.size), outside: circle) > 1_000, "\(values)")
    }

    // MARK: VoiceOver

    /// What VoiceOver reads of a row and of a header is what it read before the goal: the avatar adds nothing.
    @Test func voiceOverReadsTheRowAndTheHeaderWithoutTheAvatar() throws {
        let row = try spoken(InboxRow(thread: Self.thread))
        #expect(row == [
            .init(label: "Ada Fernsby, Bruno Quill, 2, \(MessageText.listDate(Self.date)), Lunch on Friday, Count me in.",
                  value: "Unread"),
        ])
        let date = Self.date.formatted(date: .abbreviated, time: .shortened)
        let header = try spoken(MessageHeader(message: Self.message))
        #expect(header.map(\.label) == [
            "Bruno Quill", date, "bruno@example.com", "To: Sam Tester", "Cc: Ada Fernsby",
        ])
        #expect(header.allSatisfy { $0.value.isEmpty }, "\(header)")
    }

    private struct Spoken: Equatable {
        var label: String
        var value: String
    }

    /// The accessibility elements of `view` on screen, in reading order. SwiftUI makes them only while something asks for
    /// them, such as VoiceOver, so this turns on what UI tests turn on, meanwhile.
    private func spoken(_ view: some View) throws -> [Spoken] {
        let library = try #require(dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW))
        let get = unsafeBitCast(
            try #require(dlsym(library, "_AXSAutomationEnabled")), to: (@convention(c) () -> Int32).self)
        let set = unsafeBitCast(
            try #require(dlsym(library, "_AXSSetAutomationEnabled")), to: (@convention(c) (Int32) -> Void).self)
        let wasOn = get()
        set(1)
        defer { set(wasOn) }
        let host = try ImageHost()
        defer { host.close() }
        let controller = UIHostingController(rootView: view)
        host.window.rootViewController = controller
        host.window.layoutIfNeeded()
        func elements(of object: NSObject) -> [NSObject] {
            if object.accessibilityElementsHidden { return [] }
            if object.isAccessibilityElement { return [object] }
            let children = object.accessibilityElements?.compactMap { $0 as? NSObject }
                ?? (object as? UIView)?.subviews ?? []
            return children.flatMap(elements)
        }
        return elements(of: controller.view).map {
            Spoken(label: $0.accessibilityLabel ?? "", value: $0.accessibilityValue ?? "")
        }
    }

    // MARK: Helpers

    private static let thread = InboxThread(
        id: "t", subject: "Lunch on Friday", snippet: "Count me in.", senderNames: [ada.name, bruno.name],
        lastMessageDate: date, messageCount: 2, isUnread: true, avatarSender: bruno)

    private static let message = Message(
        id: "m", threadID: "t", internalDate: date, labelIDs: [], snippet: "",
        headers: MessageHeaders(subject: "Lunch on Friday", from: bruno, to: [sam], cc: [ada]))

    private func pixels(
        of view: some View, _ scheme: ColorScheme, _ setting: Setting, width: CGFloat = 350
    ) throws -> Pixels {
        // SwiftUI's own keys for these two settings can only be read. These are the ones it reads them from.
        let renderer = ImageRenderer(content: view.frame(width: width)
            .environment(\.dynamicTypeSize, .accessibility5).environment(\.colorScheme, scheme)
            .environment(\._colorSchemeContrast, setting == .increaseContrast ? .increased : .standard)
            .environment(\._accessibilityReduceTransparency, setting == .reduceTransparency))
        renderer.scale = 3
        return try Pixels(try #require(renderer.uiImage))
    }
}
