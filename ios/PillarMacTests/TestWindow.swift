import AppKit
import SwiftUI
import Testing

/// Waits for `condition`, for up to 20 seconds (decision 0176). `seen` says what there is instead.
@MainActor
func eventually(
    seen: () -> String = { "" }, sourceLocation: SourceLocation = #_sourceLocation, _ condition: () async throws -> Bool
) async throws {
    let deadline = ContinuousClock.now + .seconds(20)
    while try await !condition() {
        try #require(ContinuousClock.now < deadline, "It didn't happen in 20 s. \(seen())", sourceLocation: sourceLocation)
        try await Task.sleep(for: .milliseconds(10))
    }
}

/// The press of a key by its code, which a keyboard sends: 36 is Return, 51 Delete, 0 A and 32 U. The system gives it the
/// characters a real press has.
@MainActor
func keyDown(_ code: CGKeyCode, _ flags: CGEventFlags = [], isARepeat: Bool = false) throws -> NSEvent {
    let event = try #require(CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true))
    event.flags = flags
    event.setIntegerValueField(.keyboardEventAutorepeat, value: isARepeat ? 1 : 0)
    return try #require(NSEvent(cgEvent: event))
}

/// A view in a window of its own that isn't on screen.
@MainActor
final class TestWindow {
    let window: NSWindow

    /// A window the app opened, rather than one of the test's own.
    init(opened window: NSWindow) { self.window = window }

    init(_ view: some View) {
        window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 1100, height: 720), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view)
        window.layoutIfNeeded()
    }

    func close() { window.close() }

    /// The window's lists, from the leading edge.
    var tables: [NSTableView] { PillarMacTests.tables(in: window.contentView ?? NSView()) }

    /// How many rows each list has.
    var lists: [Int] { tables.map(\.numberOfRows) }

    /// The view that lays out the columns.
    var columns: NSSplitView? {
        func split(in view: NSView) -> NSSplitView? {
            (view as? NSSplitView) ?? view.subviews.lazy.compactMap(split).first
        }
        return window.contentView.flatMap(split)
    }

    /// What VoiceOver reads of each row of `table`.
    func labels(ofRowsIn table: NSTableView) throws -> [String] {
        try withAccessibility {
            try (0..<table.numberOfRows).map {
                let row = try #require(table.rowView(atRow: $0, makeIfNecessary: true))
                return elements(under: row).map(words).joined(separator: " ").trimmingCharacters(in: .whitespaces)
            }
        }
    }

    /// What VoiceOver reads of the whole window.
    var text: String {
        withAccessibility { elements(under: window.contentView ?? NSView()).map(words).filter { !$0.isEmpty }.joined(separator: "\n") }
    }

    /// Whether the button with this identifier can be pressed; nil when the window has none.
    func isEnabled(_ identifier: String) -> Bool? {
        withAccessibility { element(identifier).map { $0.value(forKey: "accessibilityEnabled") as? Bool ?? false } }
    }

    /// Presses the button with this identifier as VoiceOver does. False when the window has none, or it takes no press.
    func press(_ identifier: String) -> Bool { withAccessibility { press(element(identifier)) } }

    /// The same for a button with no identifier, by its title.
    func press(titled title: String) -> Bool {
        withAccessibility { press(button(title, among: elements(under: window.contentView ?? NSView()))) }
    }

    /// The titles of the toolbar's own buttons, but for the system's, and whether each can be pressed.
    var toolbar: [(title: String, isEnabled: Bool)] {
        withAccessibility {
            toolbarElements.filter { value("accessibilityRole", of: $0) as? String == NSAccessibility.Role.button.rawValue }
                .map { (words($0), $0.value(forKey: "accessibilityEnabled") as? Bool ?? false) }
                .filter { !$0.0.contains("Sidebar") }
        }
    }

    /// Presses the toolbar's button with this title.
    func pressInToolbar(_ title: String) -> Bool { withAccessibility { press(button(title, among: toolbarElements)) } }

    private var toolbarElements: [NSObject] { window.toolbar?.items.compactMap(\.view).flatMap(elements) ?? [] }

    private func button(_ title: String, among elements: [NSObject]) -> NSObject? {
        elements.first {
            value("accessibilityRole", of: $0) as? String == NSAccessibility.Role.button.rawValue && words($0) == title
        }
    }

    private func press(_ button: NSObject?) -> Bool {
        let press = NSSelectorFromString("accessibilityPerformPress")
        guard let button, button.responds(to: press) else { return false }
        return button.perform(press) != nil
    }

    /// Presses a key as a keyboard does, through the app's queue of events: down, `repeats` more times while it is held, and up.
    func press(_ code: CGKeyCode, _ flags: CGEventFlags = [], repeats: Int = 0) async throws {
        // The app gives a window its plain keys only while it is really in front, so this does.
        let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [window] event in
            guard !event.modifierFlags.contains(.command) else { return event }
            window.sendEvent(event)
            return nil
        }
        defer { monitor.map(NSEvent.removeMonitor) }
        for time in 0...repeats {
            NSApp.postEvent(try keyDown(code, flags, isARepeat: time > 0), atStart: false)
            try await Task.sleep(for: .milliseconds(33))
        }
        let up = try #require(CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false))
        NSApp.postEvent(try #require(NSEvent(cgEvent: up)), atStart: false)
        try await Task.sleep(for: .milliseconds(33))
    }

    func resize(to size: CGSize) {
        window.setContentSize(size)
        window.layoutIfNeeded()
    }

    /// Whether something in the window took a press of the Return key.
    func pressReturn() throws -> Bool {
        window.performKeyEquivalent(with: try keyDown(36))
    }

    /// SwiftUI makes its elements only once something asks for them, as VoiceOver does by setting `AXEnhancedUserInterface`.
    private func withAccessibility<Result>(_ body: () throws -> Result) rethrows -> Result {
        func ask(_ asks: Bool) {
            NSApplication.shared.perform(
                NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: asks, with: "AXEnhancedUserInterface")
        }
        ask(true)
        defer { ask(false) }
        return try body()
    }

    private func element(_ identifier: String) -> NSObject? {
        elements(under: window.contentView ?? NSView()).first { value("accessibilityIdentifier", of: $0) as? String == identifier }
    }

    /// `object` and every element under it, which answer without declaring `NSAccessibilityProtocol`.
    private func elements(under object: NSObject) -> [NSObject] {
        [object] + (value("accessibilityChildren", of: object) as? [NSObject] ?? []).flatMap(elements)
    }

    private func words(_ object: NSObject) -> String {
        ["accessibilityLabel", "accessibilityValue"].compactMap { value($0, of: object) as? String }
            .filter { !$0.isEmpty }.joined(separator: " ")
    }

    private func value(_ key: String, of object: NSObject) -> Any? {
        object.responds(to: NSSelectorFromString(key)) ? object.value(forKey: key) : nil
    }
}
