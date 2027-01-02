import SwiftUI

/// What paints a view black in a bug report's screenshot (decisions 0041 and 0047). The iPhone app installs one that
/// uses Bugger, which builds only for iOS (`MailRedaction.swift` in the app's `Reporting` folder); this module only
/// asks for the mark.
public struct MailRedactor: Sendable {
    let mark: @MainActor @Sendable () -> AnyView

    /// `mark` makes the view that goes in the background of a view that shows mail, which the screenshot paints black.
    public init(mark: @escaping @MainActor @Sendable () -> AnyView) {
        self.mark = mark
    }
}

extension EnvironmentValues {
    /// The installed `MailRedactor`. With none, as in the Mac app, `redactedMail()` does nothing. Install it once, at
    /// the root of the window's views: a sheet or popover SwiftUI presents inherits it from its presenter, but a view
    /// in a window of its own, or one a UIKit controller hosts, doesn't, and needs its own `.environment`.
    @Entry public var mailRedactor: MailRedactor?

    /// True while a sheet is over the mail views below it, such as Settings over the inbox. What shows around the sheet
    /// is the sheet's to paint (the iPhone app's `onSheetCovering`, decision 0194).
    @Entry public var mailIsCovered = false
}

extension View {
    /// Black in a bug report's screenshot, through the installed `MailRedactor`, except while `mailIsCovered`.
    ///
    /// The screenshot paints every marked view that is in a window, without checking what covers it. A page sheet
    /// leaves the inbox in the window under it, so the marks would black out the sheet instead. A sheet hides only the
    /// mail right behind it: with the marks off, the iPhone app's `onSheetCovering` paints what shows around the sheet
    /// (decision 0194).
    ///
    /// The mark is as large as the view's layout. A view drawn past the safe area takes its mark before
    /// `ignoresSafeArea()`: put on after it, the mark ends at the safe area and the mail past it shows.
    public func redactedMail() -> some View {
        modifier(MailRedaction())
    }
}

private struct MailRedaction: ViewModifier {
    @Environment(\.mailIsCovered) private var isCovered
    @Environment(\.mailRedactor) private var redactor

    func body(content: Content) -> some View {
        // In a background, so turning the mark off and on keeps the content's own identity.
        content.background {
            if !isCovered, let redactor { redactor.mark() }
        }
    }
}
