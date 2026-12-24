import Bugger
import SwiftUI
import UIKit

extension EnvironmentValues {
    /// True while a sheet fully covers the mail views below it, such as Settings over the inbox.
    @Entry var mailIsCovered = false
}

extension View {
    /// Black in a bug report's screenshot (`buggerRedacted()`), except while `mailIsCovered`.
    ///
    /// Bugger 2.0.0 paints every marked view that is in a window, without checking what covers it. A page sheet
    /// leaves the inbox in the window under it, so the marks would black out the sheet instead. The app is
    /// iPhone-only and portrait-only, where a page sheet covers the mail below it.
    func redactedMail() -> some View {
        modifier(MailRedaction())
    }

    /// Native search lives in the system toolbar, outside the view tree that owns the results. Its query can also
    /// move with the keyboard. Cover the whole inbox surface in Bugger captures while a session can display it.
    func redactNativeSearch(inProgress: Bool) -> some View {
        background {
            if inProgress {
                Color.clear
                    .redactedMail()
                    .ignoresSafeArea()
            }
        }
    }

    /// Calls `onChange(true)` once the sheet this view is in has finished appearing, and `onChange(false)` as
    /// soon as it starts to go. So the mail under it is marked again before any of it shows.
    func onSheetCovering(_ onChange: @escaping @MainActor (Bool) -> Void) -> some View {
        background(SheetAppearanceReader(onChange: onChange))
    }
}

private struct MailRedaction: ViewModifier {
    @Environment(\.mailIsCovered) private var isCovered

    func body(content: Content) -> some View {
        // In a background, so turning the mark off and on keeps the content's own identity.
        content.background {
            if !isCovered { Color.clear.buggerRedacted() }
        }
    }
}

/// A view controller inside the sheet, which UIKit tells when the sheet has appeared and when it starts to go.
private struct SheetAppearanceReader: UIViewControllerRepresentable {
    let onChange: @MainActor (Bool) -> Void

    func makeUIViewController(context: Context) -> Controller {
        let controller = Controller()
        controller.onChange = onChange
        return controller
    }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.onChange = onChange
    }

    final class Controller: UIViewController {
        var onChange: (@MainActor (Bool) -> Void)?

        override func viewDidLoad() {
            super.viewDidLoad()
            view.isUserInteractionEnabled = false
            view.backgroundColor = .clear
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            onChange?(true)
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            onChange?(false)
        }
    }
}
