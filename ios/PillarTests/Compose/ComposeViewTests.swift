import ComposeFeature
import Foundation
import PillarAvatars
import PillarStore
import PillarSync
import SwiftUI
import Testing
import UIKit
@testable import Pillar

/// The compose sheet itself (`ComposeView`), on screen in the test host on the fixture's send-as list, read and driven
/// through its accessibility elements as the UI tests read and tap it: a control's own action runs, focus moves
/// through the view's `@FocusState` and its `onChange(of: focus)`, and text goes in through the field's text view, so
/// what is checked is the view's wiring to `ComposeModel`, not the model alone. Made-up people on example.com.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct ComposeViewTests {
    /// Cc and Bcc show on a tap of the Cc/Bcc control, with the cursor in Cc, and hide again once both are empty and
    /// the cursor leaves them. Filled and closed, the control says which hold addresses and how many, and VoiceOver
    /// reads the same. Was the UI test `testCcBccOpensClosesAndReadsWhatItHolds`.
    @Test func ccAndBccOpenOnTheControlCloseOnceEmptyAndTheControlReadsWhatTheyHold() async throws {
        let screen = try await ComposeScreen.newMail()
        defer { screen.close() }
        #expect(screen.label(of: ComposeView.ID.copyFields) == "Cc/Bcc")
        #expect(!screen.shows(ComposeView.ID.cc), "A new mail opened with Cc showing")
        #expect(!screen.shows(ComposeView.ID.bcc), "A new mail opened with Bcc showing")

        // Opened and left empty, they hide once the cursor goes elsewhere.
        try screen.tap(ComposeView.ID.copyFields)
        try await screen.until("the tap shows Cc and Bcc with the cursor in Cc") {
            screen.shows(ComposeView.ID.cc) && screen.shows(ComposeView.ID.bcc)
                && screen.cursor == ComposeView.ID.cc
        }
        try await screen.focus(ComposeView.ID.subject)
        try await screen.until("empty Cc and Bcc hide with the cursor elsewhere") {
            !screen.shows(ComposeView.ID.cc) && !screen.shows(ComposeView.ID.bcc)
        }

        // Filled, then closed with the control.
        try screen.tap(ComposeView.ID.copyFields)
        try await screen.until("the tap puts the cursor in Cc") { screen.cursor == ComposeView.ID.cc }
        try await screen.type("cleo@example.com, dev@example.com")
        try screen.tap(ComposeView.ID.copyFields)
        try await screen.until("the control closes Cc and Bcc and reads Cc 2") {
            !screen.shows(ComposeView.ID.cc) && !screen.shows(ComposeView.ID.bcc)
                && screen.label(of: ComposeView.ID.copyFields) == "Cc 2"
        }
    }

    /// One insert of two addresses, as text replacement, a QuickType suggestion or dictation puts in, gives Cc both
    /// and says nothing: the field's text binding reports it twice, and the second report refused the first address as
    /// "already in Cc" (PILLAR-297).
    @Test func oneInsertOfTwoAddressesMakesTwoChipsAndNoNotice() async throws {
        let screen = try await ComposeScreen.newMail()
        defer { screen.close() }
        try screen.tap(ComposeView.ID.copyFields)
        try await screen.until("the tap puts the cursor in Cc") { screen.cursor == ComposeView.ID.cc }
        try await screen.type("cleo@example.com, dev@example.com")
        let cc = screen.model.list(.cc)
        #expect((cc.chips.map(\.text) + [cc.entry]).filter { !$0.isEmpty } == ["cleo@example.com", "dev@example.com"])
        #expect(screen.model.notice == nil, "One insert was read twice")
        #expect(screen.text(of: ComposeView.ID.cc) == screen.model.list(.cc).entry)
    }

    /// The Cc/Bcc control closes the rows while the cursor is in a Bcc with an entry that isn't an address: the cursor
    /// stays, and the row stays with it as the entry is corrected, until the cursor leaves. Was the UI test
    /// `testABccWithTheCursorStaysWhenTheControlClosesTheRows`.
    @Test func aBccWithTheCursorStaysWhenTheControlClosesTheRows() async throws {
        let screen = try await ComposeScreen.newMail()
        defer { screen.close() }
        try screen.tap(ComposeView.ID.copyFields)
        try await screen.until("the tap shows Bcc with the cursor in Cc") {
            screen.shows(ComposeView.ID.bcc) && screen.cursor == ComposeView.ID.cc
        }
        try await screen.focus(ComposeView.ID.bcc)
        try await screen.type("dev@")
        try screen.tap(ComposeView.ID.copyFields)
        try await screen.until("the control closes Cc") { !screen.shows(ComposeView.ID.cc) }
        #expect(screen.shows(ComposeView.ID.bcc), "The Bcc with the cursor was hidden")
        #expect(screen.cursor == ComposeView.ID.bcc, "The control moved the cursor out of the invalid Bcc")

        try await screen.type("example.com")
        #expect(screen.shows(ComposeView.ID.bcc), "Correcting the entry hid the Bcc with the cursor in it")
        #expect(screen.cursor == ComposeView.ID.bcc, "Correcting the entry took the cursor out of Bcc")
        #expect(screen.text(of: ComposeView.ID.bcc) == "dev@example.com")

        try await screen.focus(ComposeView.ID.subject)
        try await screen.until("the valid Bcc hides once the cursor leaves, and the control reads Bcc 1") {
            !screen.shows(ComposeView.ID.bcc) && screen.label(of: ComposeView.ID.copyFields) == "Bcc 1"
        }
    }

    /// A Bcc with an entry that isn't an address stays shown, with its line, when the Cc/Bcc control closes the rows.
    /// Was the UI test `testAnInvalidBccStaysShownWhenCcAndBccClose`.
    @Test func anInvalidBccStaysShownWithItsLineWhenTheControlClosesTheRows() async throws {
        let screen = try await ComposeScreen.newMail()
        defer { screen.close() }
        try screen.tap(ComposeView.ID.copyFields)
        try await screen.until("the tap shows Bcc with the cursor in Cc") {
            screen.shows(ComposeView.ID.bcc) && screen.cursor == ComposeView.ID.cc
        }
        try await screen.focus(ComposeView.ID.bcc)
        try await screen.type("dev@")
        try await screen.focus(ComposeView.ID.subject)
        try screen.tap(ComposeView.ID.copyFields)
        try await screen.until("the control closes Cc") { !screen.shows(ComposeView.ID.cc) }
        #expect(screen.shows(ComposeView.ID.bcc), "The Bcc with an entry that isn't an address was hidden")
        let line = try #require(screen.label(of: ComposeView.ID.invalid("bcc")), "No \"Not an address\" line for Bcc")
        #expect(line.contains("dev@"), "Got: \(line)")
    }

    /// A summary never hides an entry that isn't an address: To stays expanded, with its error line, once the cursor
    /// moves on. Was the UI test `testToStaysExpandedWhileItHoldsAnEntryThatIsNotAnAddress`.
    @Test func toStaysExpandedWithItsLineWhileItHoldsAnEntryThatIsNotAnAddress() async throws {
        let screen = try await ComposeScreen.newMail()
        defer { screen.close() }
        try await screen.type("ada@example.com, oops")
        try await screen.focus(ComposeView.ID.subject)
        try await screen.type("Spring fair")
        #expect(screen.shows(ComposeView.ID.to), "To collapsed over an entry that isn't an address")
        #expect(screen.shows(ComposeView.ID.invalid("to")), "No error line")
        #expect(!screen.shows(ComposeView.ID.toSummary))
    }

    /// The sending address is one element: "From" to VoiceOver with the address as its value. Was the UI test
    /// `testTheFromAddressReadsAsFromWithTheAddressAsItsValue`.
    @Test func theFromAddressReadsAsFromWithTheAddressAsItsValue() async throws {
        let screen = try await ComposeScreen.newMail()
        defer { screen.close() }
        try await screen.until("From reads the default address") {
            screen.value(of: ComposeView.ID.from) == ComposeFixture.primary.address
        }
        #expect(screen.elements(ComposeView.ID.from).count == 1)
        #expect(screen.label(of: ComposeView.ID.from) == "From")
    }
}

/// `ComposeView` on screen in a key window of the test host's scene until `close()`, with its accessibility elements
/// made, as UI tests and VoiceOver have them made. Elements are found by their `ComposeView.ID` identifiers. Unlike
/// `render(_:)`, which takes its window down at once, this keeps the view installed, so its tasks, focus and
/// `onChange` handlers run as the test drives it.
@MainActor
final class ComposeScreen {
    let model: ComposeModel
    let window: UIWindow
    private let previousKey: UIWindow?
    private let setAutomation: @convention(c) (Int32) -> Void
    private let automationWasOn: Int32

    /// A new mail on `store`, or else the fixture's send-as list, with what its avatars show (`photos`, `icons`) and the
    /// cursor in To, where the sheet puts it on open. Put there by the test too: the sheet's own opening focus
    /// (`placeCursor`) is set on its first turn, before the field is focusable, and in a window where nothing else
    /// changes it lands only at the next update, which a tap would make, and the late focus in To would then close the
    /// rows the tap opened.
    /// It takes the key window's turn (`KeyWindowTurn`), which `close()` gives back.
    static func newMail(
        on store: MailStore? = nil, photos: ContactPhotos? = nil, icons: DomainIcons? = nil
    ) async throws -> ComposeScreen {
        let model = ComposeOpener.newMail(on: try store ?? ComposeFixture.store())
        await KeyWindowTurn.take()
        let screen: ComposeScreen
        do { screen = try ComposeScreen(model: model, photos: photos, icons: icons) } catch { KeyWindowTurn.give(); throw error }
        var ready = false
        defer { if !ready { screen.close() } }
        #expect(model.openingField == .to)
        try await screen.until("To is there") { screen.shows(ComposeView.ID.to) }
        try await screen.focus(ComposeView.ID.to)
        ready = true
        return screen
    }

    private init(model: ComposeModel, photos: ContactPhotos?, icons: DomainIcons?) throws {
        self.model = model
        // SwiftUI makes accessibility elements only while something asks for them: turn on what UI tests turn on.
        let library = try #require(dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW))
        let get = unsafeBitCast(
            try #require(dlsym(library, "_AXSAutomationEnabled")), to: (@convention(c) () -> Int32).self)
        setAutomation = unsafeBitCast(
            try #require(dlsym(library, "_AXSSetAutomationEnabled")), to: (@convention(c) (Int32) -> Void).self)
        automationWasOn = get()
        setAutomation(1)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        previousKey = scene.keyWindow
        window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = UIHostingController(
            rootView: ComposeView(model: model, onClose: {}).environment(\.contactPhotos, photos)
                .environment(\.domainIcons, icons))
        // Key, so a field can take the cursor.
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
    }

    func close() {
        window.endEditing(true)
        window.isHidden = true
        window.rootViewController = nil
        previousKey?.makeKey()
        model.close()
        setAutomation(automationWasOn)
        KeyWindowTurn.give()
    }

    /// Waits a turn at a time, for up to about 5 seconds, for `condition`, and fails with `what` if it never holds.
    func until(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<250 where !condition() { try await Task.sleep(for: .milliseconds(20)) }
        try #require(condition(), "Never: \(what)")
    }

    /// The accessibility elements with identifier `id`, in the window as it is now.
    func elements(_ id: String) -> [NSObject] {
        guard let root = window.rootViewController?.view else { return [] }
        return Self.tree(root).filter { $0.isAccessibilityElement && Self.identifier(of: $0) == id }
    }

    func shows(_ id: String) -> Bool { !elements(id).isEmpty }

    func label(of id: String) -> String? { elements(id).first?.accessibilityLabel }

    func value(of id: String) -> String? { elements(id).first?.accessibilityValue }

    /// The text in field `id`'s text view.
    func text(of id: String) -> String? {
        switch elements(id).first {
        case let view as UITextView: view.text
        case let field as UITextField: field.text
        default: nil
        }
    }

    /// Activates the control `id`, as a tap or VoiceOver's double-tap does: its own action runs.
    func tap(_ id: String) throws {
        let control = try #require(elements(id).first, "No \(id)")
        try #require(control.accessibilityActivate(), "\(id) didn't activate")
    }

    /// Puts the cursor in field `id`, as a tap on it does, and waits for the sheet to hear of it (`focusMoved(to:)`).
    func focus(_ id: String) async throws {
        let field = try #require(elements(id).first as? UIView, "No field \(id)")
        try #require(field.becomeFirstResponder(), "\(id) didn't take the cursor")
        try await until("the sheet's model hears that the cursor is in \(id)") {
            cursor == id && reportedField == Self.field(id)
        }
    }

    /// `ComposeModel.focused`, by reflection, since it is internal to its module and nothing public says it for every
    /// field. Nil if the property is renamed, so `focus(_:)` then fails.
    private var reportedField: ComposeModel.Field? {
        Mirror(reflecting: model).descendant("_focused") as? ComposeModel.Field
    }

    private static func field(_ id: String) -> ComposeModel.Field? {
        [ComposeView.ID.to: .to, ComposeView.ID.cc: .cc, ComposeView.ID.bcc: .bcc,
         ComposeView.ID.subject: .subject, ComposeView.ID.body: .body][id]
    }

    /// The identifier of the field with the cursor, or nil for none.
    var cursor: String? {
        Self.firstResponder(in: window).map { Self.identifier(of: $0) }
    }

    /// Types `text` into the field with the cursor, through its text view, as the keyboard does: `RecipientKeys`
    /// sees each separator as it does a typed one. Then lets the view's update run.
    func type(_ text: String) async throws {
        let field = try #require(Self.firstResponder(in: window) as? UIKeyInput, "No field has the cursor")
        // A recipient field's key handler attaches on the turns after it takes the cursor (`RecipientKeys`).
        try await Task.sleep(for: .milliseconds(150))
        field.insertText(text)
        try await Task.sleep(for: .milliseconds(100))
    }

    private static func tree(_ object: NSObject) -> [NSObject] {
        let children = object.accessibilityElements?.compactMap { $0 as? NSObject }
            ?? (object as? UIView)?.subviews ?? []
        return [object] + children.flatMap(tree)
    }

    /// SwiftUI's accessibility elements answer `accessibilityIdentifier` without declaring the protocol for it.
    private static func identifier(of object: NSObject) -> String {
        guard object.responds(to: NSSelectorFromString("accessibilityIdentifier")) else { return "" }
        return object.value(forKey: "accessibilityIdentifier") as? String ?? ""
    }

    private static func firstResponder(in view: UIView) -> UIView? {
        if view.isFirstResponder { return view }
        return view.subviews.lazy.compactMap { firstResponder(in: $0) }.first
    }
}
