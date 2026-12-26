import SwiftUI
import UIKit

/// The Return key, Backspace and pastes in a recipient field's entry, handled as they arrive rather than read back
/// from the text afterwards. The entry wraps (a SwiftUI text field with a vertical axis, PILLAR-203), and there Return
/// types a line break rather than submitting. Once the field has the cursor, this sits between its text view and the
/// delegate SwiftUI gave it: Return puts nothing in and calls `onReturn`, a Backspace in the empty entry calls
/// `onBackspaceInEmpty` (PILLAR-208), and a paste with line breaks goes in with commas between its lines
/// (`ComposeModel.recipientInput`). Every other call goes on to SwiftUI's delegate as it is.
struct RecipientKeys: UIViewRepresentable {
    /// Whether the field has the cursor, so its text view is the first responder.
    let isActive: Bool
    let onReturn: () -> Void
    /// A Backspace with the field's text empty, which deletes nothing.
    let onBackspaceInEmpty: () -> Void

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
        guard isActive else { return }
        // On the next turns, once the field has become the first responder: focus moves after this update.
        Task { @MainActor [weak view] in
            for _ in 0..<20 {
                if let textView = view?.window.flatMap(Self.firstResponder(in:)) {
                    handler.attach(to: textView)
                    return
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    /// The text view with the cursor under `view`, if any.
    private static func firstResponder(in view: UIView) -> UITextView? {
        if let textView = view as? UITextView, textView.isFirstResponder { return textView }
        for subview in view.subviews {
            if let found = firstResponder(in: subview) { return found }
        }
        return nil
    }
}

/// The delegate `RecipientKeys` puts in front of SwiftUI's on To's text view. It answers whether a change goes in,
/// and passes every other delegate call to SwiftUI's delegate.
@MainActor
final class RecipientKeyHandler: NSObject, UITextViewDelegate {
    var onReturn: () -> Void = {}
    var onBackspaceInEmpty: () -> Void = {}
    /// SwiftUI's delegate, which keeps the field's text binding up to date. The text view holds it only weakly, as
    /// it does its delegate, so SwiftUI keeps owning it. UIKit asks `responds(to:)` and `forwardingTarget(for:)`,
    /// which NSObject declares nonisolated, only on the main thread, where this is set.
    nonisolated(unsafe) private weak var swiftUIDelegate: UITextViewDelegate?

    func attach(to textView: UITextView) {
        guard textView.delegate !== self else { return }
        swiftUIDelegate = textView.delegate
        textView.delegate = self
    }

    /// UIKit asks this, rather than the one-range version, of a delegate that has it (iOS 26 on), as SwiftUI's does.
    func textView(
        _ textView: UITextView, shouldChangeTextInRanges ranges: [NSValue], replacementText text: String
    ) -> Bool {
        switch ComposeModel.recipientInput(text) {
        case .next:
            onReturn()
            return false
        case .insert(let joined):
            // In place of the selection, through the text view, so SwiftUI's delegate hears of it as of typing.
            textView.insertText(joined)
            return false
        case .asTyped:
            if text.isEmpty, textView.text.isEmpty {
                onBackspaceInEmpty()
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

    nonisolated override func responds(to selector: Selector!) -> Bool {
        super.responds(to: selector) || (swiftUIDelegate?.responds(to: selector) ?? false)
    }

    nonisolated override func forwardingTarget(for selector: Selector!) -> Any? {
        swiftUIDelegate
    }
}
