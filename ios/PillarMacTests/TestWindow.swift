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

/// A view in a window of its own that isn't on screen.
@MainActor
final class TestWindow {
    private let window: NSWindow

    init(_ view: some View) {
        window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 1100, height: 720), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view)
        window.layoutIfNeeded()
    }

    /// Closes the window and takes its view out, which is what ends what the view started, as a closed window's does.
    func close() {
        window.contentView = nil
        window.close()
    }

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
    func press(_ identifier: String) -> Bool {
        withAccessibility {
            let press = NSSelectorFromString("accessibilityPerformPress")
            guard let button = element(identifier), button.responds(to: press) else { return false }
            return button.perform(press) != nil
        }
    }

    func resize(to size: CGSize) {
        window.setContentSize(size)
        window.layoutIfNeeded()
    }

    /// Whether something in the window took a press of the Return key.
    func pressReturn() throws -> Bool {
        let event = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
            characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        return window.performKeyEquivalent(with: event)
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
        // The lists' rows too, which a list makes only as they are asked for.
        let rows = tables.flatMap { table in
            (0..<table.numberOfRows).compactMap { table.rowView(atRow: $0, makeIfNecessary: true) }
        }
        return ([window.contentView ?? NSView()] + rows).lazy.flatMap(elements).first {
            value("accessibilityIdentifier", of: $0) as? String == identifier
        }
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
