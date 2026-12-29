import ComposeFeature
import SwiftUI
import UIKit

/// The Return key, Backspace and pastes in a recipient field's entry, handled as they arrive rather than read back
/// from the text afterwards. The entry wraps (a SwiftUI text field with a vertical axis, PILLAR-203), and there Return
/// types a line break rather than submitting. Once the field has the cursor, this sits between its text view and the
/// delegate SwiftUI gave it: Return puts nothing in and calls `onReturn`, a Backspace in the empty entry calls
/// `onBackspaceInEmpty` (PILLAR-208), and a change with a separator in it, a paste with line breaks too (with commas
/// between its lines, `ComposeModel.recipientInput`), goes to `onSeparated` with the text it would leave, for the
/// field to make chips of, or, as a paste, to `onPasted` (PILLAR-209). Every other call goes on to SwiftUI's delegate as it is.
struct RecipientKeys: UIViewRepresentable {
    /// Whether the field has the cursor, so its text view is the first responder.
    let isActive: Bool
    let onReturn: () -> Void
    /// A Backspace with the field's text empty, which deletes nothing.
    let onBackspaceInEmpty: () -> Void
    /// A change that puts a separator in (a comma, a semicolon or white space), with the text it would leave. It
    /// doesn't go into the text view: the field makes chips of it, and returns what is left for the text view.
    let onSeparated: (String) -> String
    /// A paste, or any change of more than one character with a separator in it, with the text it would leave. The
    /// field makes a chip of every entry in it, the last too, and returns what is left for the text view (PILLAR-209).
    let onPasted: (String) -> String

    func makeCoordinator() -> RecipientKeyHandler { RecipientKeyHandler() }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        let handler = context.coordinator
        handler.onReturn = onReturn
        handler.onBackspaceInEmpty = onBackspaceInEmpty
        handler.onSeparated = onSeparated
        handler.onPasted = onPasted
        handler.isActive = isActive
        guard isActive else { return }
        // On the next turns, once the field's own text view has become the first responder: focus moves after this
        // update. Never another field's, such as the one the cursor is leaving, which still has it for a while after
        // Next (PILLAR-208).
        Task { @MainActor [weak view] in
            for _ in 0..<20 {
                guard handler.isActive else { return }
                if let view, let textView = Self.ownTextView(of: view, in: view.window), textView.isFirstResponder {
                    handler.attach(to: textView)
                    return
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    /// The field's own text view: the one under `root`, the window, that `marker`, the entry's background, overlaps
    /// most.
    static func ownTextView(of marker: UIView, in root: UIView?) -> UITextView? {
        guard let root else { return nil }
        let frame = marker.convert(marker.bounds, to: root)
        func overlap(_ textView: UITextView) -> CGFloat {
            let shared = textView.convert(textView.bounds, to: root).intersection(frame)
            return shared.isNull ? 0 : shared.width * shared.height
        }
        return textViews(in: root).filter { overlap($0) > 0 }.max { overlap($0) < overlap($1) }
    }

    private static func textViews(in view: UIView) -> [UITextView] {
        (view as? UITextView).map { [$0] } ?? view.subviews.flatMap(textViews(in:))
    }
}

/// The delegate `RecipientKeys` puts in front of SwiftUI's on To's text view. It answers whether a change goes in,
/// and passes every other delegate call to SwiftUI's delegate.
@MainActor
final class RecipientKeyHandler: NSObject, UITextViewDelegate {
    var onReturn: () -> Void = {}
    var onBackspaceInEmpty: () -> Void = {}
    var onSeparated: (String) -> String = { $0 }
    var onPasted: (String) -> String = { $0 }
    /// Whether its field has the cursor. While it hasn't, every change goes on to SwiftUI's delegate as it is, so a
    /// text view this was put in front of by a race with a focus change, such as the message's, types as ever.
    var isActive = true
    /// SwiftUI's delegate, which keeps the field's text binding up to date. The text view holds it only weakly, as
    /// it does its delegate, so SwiftUI keeps owning it. UIKit asks `responds(to:)` and `forwardingTarget(for:)`,
    /// which NSObject declares nonisolated, only on the main thread, where this is set.
    nonisolated(unsafe) private weak var swiftUIDelegate: UITextViewDelegate?

    func attach(to textView: UITextView) {
        guard textView.delegate !== self else { return }
        // Never in front of another handler: the two would ask each other for every call SwiftUI's delegate answers.
        let current = textView.delegate
        swiftUIDelegate = (current as? RecipientKeyHandler)?.swiftUIDelegate ?? current
        textView.delegate = self
    }

    /// UIKit asks this, rather than the one-range version, of a delegate that has it (iOS 26 on), as SwiftUI's does.
    func textView(
        _ textView: UITextView, shouldChangeTextInRanges ranges: [NSValue], replacementText text: String
    ) -> Bool {
        switch isActive ? ComposeModel.recipientInput(text) : .asTyped {
        case .next:
            onReturn()
            return false
        case .insert(let joined):
            // In place of the selection, handed to the field, which makes chips of the addresses (PILLAR-208).
            separated(textView, ranges, joined, pasted: true)
            return false
        case .asTyped:
            if isActive, text.isEmpty, textView.text.isEmpty {
                onBackspaceInEmpty()
                return false
            }
            // Handed to the field rather than typed: a text view that typed it and then had its text replaced by
            // the field's could report the typed text again, which made the chip twice.
            if isActive, text.unicodeScalars.contains(where: Self.separators.contains) {
                separated(textView, ranges, text, pasted: text.count > 1)
                return false
            }
            guard let swiftUIDelegate else { return true }
            if let answer = swiftUIDelegate.textView?(textView, shouldChangeTextInRanges: ranges, replacementText: text) {
                return answer
            }
            let union = ranges.map(\.rangeValue).reduce(ranges.first?.rangeValue ?? NSRange()) { NSUnionRange($0, $1) }
            return swiftUIDelegate.textView?(textView, shouldChangeTextIn: union, replacementText: text) ?? true
        }
    }

    /// Hands the field the text view's text with `text` in place of `ranges`, and gives the text view what the field
    /// leaves at once, so the next key is judged against it rather than against the text just made chips.
    private func separated(_ textView: UITextView, _ ranges: [NSValue], _ text: String, pasted: Bool = false) {
        let union = ranges.map(\.rangeValue).reduce(ranges.first?.rangeValue ?? NSRange()) { NSUnionRange($0, $1) }
        let current = textView.text as NSString
        guard union.location != NSNotFound, NSMaxRange(union) <= current.length else { return }
        let whole = current.replacingCharacters(in: union, with: text)
        textView.text = pasted ? onPasted(whole) : onSeparated(whole)
    }

    private static let separators = CharacterSet(charactersIn: ",;").union(.whitespacesAndNewlines)

    nonisolated override func responds(to selector: Selector!) -> Bool {
        super.responds(to: selector) || (swiftUIDelegate?.responds(to: selector) ?? false)
    }

    nonisolated override func forwardingTarget(for selector: Selector!) -> Any? {
        swiftUIDelegate
    }
}

#if DEBUG
extension RecipientKeyHandler {
    /// UI tests only (`UITestScenarios.pasteName`, PILLAR-209): pastes the general pasteboard into the recipient field
    /// that has the cursor, through UIKit's own `paste(_:)` on its text view, which asks this handler about the change
    /// as a paste from the edit menu or Command-V does. It waits, for up to two seconds, until the field's handler is
    /// in front of the text view. A read of another app's pasteboard from code needs the app's paste permission, which
    /// `scripts/test-ios` grants the simulator (`simctl privacy grant pasteboard`): without it, the system's prompt
    /// can't be answered from a test, and the paste is denied silently.
    static func pasteForUITests() async {
        for _ in 0..<40 {
            let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
            if let textView = windows.lazy.compactMap({ focusedRecipientTextView(in: $0) }).first {
                textView.paste(nil)
                return
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    private static func focusedRecipientTextView(in view: UIView) -> UITextView? {
        if let textView = view as? UITextView, textView.isFirstResponder,
           let handler = textView.delegate as? RecipientKeyHandler, handler.isActive {
            return textView
        }
        return view.subviews.lazy.compactMap(focusedRecipientTextView(in:)).first
    }
}
#endif
