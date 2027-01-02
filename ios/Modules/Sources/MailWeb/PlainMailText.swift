import PillarSync
import SwiftUI

/// A mail's body as plain text, selectable, with its web links tappable. A view of its own, so the links are looked
/// for again only when the text changes, not each time the thread is drawn. A long text shows at once and gets its
/// links when they are found, off the main thread: 1 MB takes about a second.
public struct PlainMailText: View {
    private let text: String
    /// The long text last looked through, and it with its links.
    @State private var found: (text: String, linked: AttributedString)?

    /// The longest text, in UTF-8 bytes, whose links are looked for as it is drawn.
    private static let short = 10_000

    public init(text: String) {
        self.text = text
    }

    public var body: some View {
        Text(shown)
            .textSelection(.enabled)
            .task(id: text) {
                guard text.utf8.count > Self.short, found?.text != text else { return }
                let text = text
                let linked = await Task.detached { MessageText.linked(text) }.value
                if !Task.isCancelled { found = (text, linked) }
            }
    }

    private var shown: AttributedString {
        if text.utf8.count <= Self.short { return MessageText.linked(text) }
        if let found, found.text == text { return found.linked }
        return AttributedString(text)
    }
}
