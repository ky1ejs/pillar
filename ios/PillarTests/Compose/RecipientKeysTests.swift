import Testing
import UIKit
@testable import Pillar

/// The keys of the recipient fields (`RecipientKeys`), on text views of the test's own.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct RecipientKeysTests {
    /// PILLAR-204: on To's text view, Return leaves the text and its selection as they were and moves on, whatever
    /// is selected; a pasted list goes to the field, in place of the selection, with commas between its lines. Other
    /// typing goes to SwiftUI's delegate.
    @Test func toHandlesReturnAndPasteAsTheyArrive() {
        let textView = UITextView()
        let swiftUI = RecordingTextViewDelegate()
        textView.delegate = swiftUI
        let handler = RecipientKeyHandler()
        var returns = 0
        handler.onReturn = { returns += 1 }
        handler.attach(to: textView)
        #expect(textView.delegate === handler)
        textView.text = "ada@example.com"

        // A double-tap selects the whole address; Return over it, as over a cursor mid-address, keeps it.
        let whole = NSRange(location: 0, length: 15)
        textView.selectedRange = whole
        #expect(!handler.textView(textView, shouldChangeTextInRanges: [NSValue(range: whole)], replacementText: "\n"))
        #expect(textView.text == "ada@example.com")
        #expect(textView.selectedRange == whole)
        let midAddress = [NSValue(range: NSRange(location: 4, length: 0))]
        #expect(!handler.textView(textView, shouldChangeTextInRanges: midAddress, replacementText: "\n"))
        #expect(textView.text == "ada@example.com")
        #expect(returns == 2)

        let end = [NSValue(range: NSRange(location: 15, length: 0))]
        #expect(handler.textView(textView, shouldChangeTextInRanges: end, replacementText: "b"))
        #expect(swiftUI.asked == ["b"])

        // PILLAR-208: a separator, typed or in a paste, is handed to the field with the text it would leave, for
        // chips, and the text view takes what the field leaves at once, so the next key is judged against that.
        var separated: [String] = []
        handler.onSeparated = { separated.append($0); return "" }
        #expect(!handler.textView(textView, shouldChangeTextInRanges: end, replacementText: ","))
        #expect(textView.text == "")
        #expect(!handler.textView(
            textView, shouldChangeTextInRanges: [NSValue(range: textView.selectedRange)], replacementText: " "))
        #expect(separated == ["ada@example.com,", " "], "The space after the comma came against the stale address")
        textView.text = "ada@example.com"
        // PILLAR-209: a paste, with the text it would leave, goes to the field as a list, not as typed separators.
        var pasted: [String] = []
        handler.onPasted = { pasted.append($0); return "" }
        #expect(!handler.textView(
            textView, shouldChangeTextInRanges: end, replacementText: ", bruno@example.com\ncleo@example.com\n"))
        #expect(textView.text == "")
        separated.removeFirst(2)
        #expect(separated.isEmpty, "A paste went to the typed separators' hook")
        #expect(pasted == ["ada@example.com, bruno@example.com, cleo@example.com"])
        #expect(returns == 2)
        #expect(swiftUI.asked == ["b"], "SwiftUI's delegate heard of a separator")
        textView.text = "ada@example.com, bruno@example.com, cleo@example.com"

        // PILLAR-208: a Backspace in the empty entry deletes nothing and is handed on; one with text deletes as ever.
        var backspaces = 0
        handler.onBackspaceInEmpty = { backspaces += 1 }
        let before = swiftUI.asked.count
        #expect(handler.textView(
            textView, shouldChangeTextInRanges: [NSValue(range: NSRange(location: 50, length: 1))],
            replacementText: ""))
        #expect(backspaces == 0)
        textView.text = ""
        #expect(!handler.textView(
            textView, shouldChangeTextInRanges: [NSValue(range: NSRange(location: 0, length: 0))], replacementText: ""))
        #expect(backspaces == 1)
        #expect(swiftUI.asked.count == before + 1, "SwiftUI's delegate heard of the empty Backspace")
    }

    /// PILLAR-208: each field's handler goes on its own text view, the one its entry's background lies over, never
    /// the one with the cursor elsewhere in the window; and one put on a text view another handler is on takes
    /// SwiftUI's delegate from it, so the two never pass calls to each other.
    @Test func eachRecipientHandlerGoesOnItsOwnFieldsTextView() {
        let window = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 300))
        let cc = UITextView(frame: CGRect(x: 40, y: 50, width: 280, height: 30))
        let bcc = UITextView(frame: CGRect(x: 40, y: 90, width: 280, height: 30))
        let marker = UIView(frame: CGRect(x: 40, y: 90, width: 280, height: 30))
        for view in [cc, bcc, marker] { window.addSubview(view) }
        #expect(RecipientKeys.ownTextView(of: marker, in: window) === bcc)
        marker.frame.origin.y = 50
        #expect(RecipientKeys.ownTextView(of: marker, in: window) === cc)
        marker.frame.origin.y = 200
        #expect(RecipientKeys.ownTextView(of: marker, in: window) == nil)

        let swiftUI = RecordingTextViewDelegate()
        cc.delegate = swiftUI
        let first = RecipientKeyHandler(), second = RecipientKeyHandler()
        first.attach(to: cc)
        second.attach(to: cc)
        first.attach(to: cc)
        #expect(cc.delegate === first)
        #expect(first.responds(to: #selector(UITextViewDelegate.textViewDidChange(_:))))
        #expect(!first.responds(to: #selector(UITextViewDelegate.textViewDidBeginEditing(_:))))
        cc.text = "a"
        (first as UITextViewDelegate).textViewDidChange?(cc)
        #expect(swiftUI.changes == 1, "SwiftUI's delegate isn't the one the handler passes calls to")
    }
}

/// Stands in for the delegate SwiftUI gives a text field's text view: it records what it was asked to let in, and
/// each change.
@MainActor
private final class RecordingTextViewDelegate: NSObject, UITextViewDelegate {
    var asked: [String] = []
    var changes = 0

    func textView(
        _ textView: UITextView, shouldChangeTextInRanges ranges: [NSValue], replacementText text: String
    ) -> Bool {
        asked.append(text)
        return true
    }

    func textViewDidChange(_ textView: UITextView) {
        changes += 1
    }
}
