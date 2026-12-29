import Bugger
import PillarUI
import SwiftUI
import UIKit

extension MailRedactor {
    /// The mark Bugger paints black in a bug report's screenshot (`buggerRedacted()`). Bugger 2.1.0 paints every marked
    /// view that is in a window, without checking what covers it: `redactedMail()` and `mailIsCovered`, in `PillarUI`,
    /// hold the mark back while a sheet covers the mail.
    static let bugger = MailRedactor { AnyView(Color.clear.buggerRedacted()) }
}

/// Stops the app at launch if no mail redaction is installed: without one, every view of mail would show in a bug
/// report's screenshot, and nothing else would say so. `RootView` calls it as it appears; `fail` is for the tests.
func requireMailRedaction(_ redactor: MailRedactor?, fail: (String) -> Void = { preconditionFailure($0) }) {
    if redactor == nil {
        fail("No MailRedactor is installed, so bug report screenshots would show mail. PillarApp must install one.")
    }
}

extension View {
    /// Installs `MailRedactor.bugger` for `redactedMail()` in this view and in the sheets and popovers it presents.
    /// `PillarApp` does it once, at the root of the window. A view in a window of its own, or one a UIKit controller
    /// hosts, has to install it again (the tests' windows do).
    func installsMailRedaction() -> some View {
        environment(\.mailRedactor, .bugger)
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
