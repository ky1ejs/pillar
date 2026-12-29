import ComposeFeature
import PillarStore
import Testing
@testable import Pillar

/// The list of recipient suggestions (`RecipientSuggestionList`). Made-up people on example.com.
@MainActor
struct RecipientSuggestionListTests {
    static let mayaChen = RecipientSuggestion(name: "Maya Chen", address: "maya@example.com")
    static let studioMaya = RecipientSuggestion(name: "Maya Chen", address: "mchen@studio.example.com")
    static let mayPatel = RecipientSuggestion(name: "May Patel", address: "may@example.com")
    static let mays = [mayaChen, studioMaya, mayPatel]

    @Test func theListRenders() throws {
        try render(RecipientSuggestionList(suggestions: Self.mays + [
            RecipientSuggestion(name: "", address: "cleo@example.com"),
        ]) { _ in })
    }
}
