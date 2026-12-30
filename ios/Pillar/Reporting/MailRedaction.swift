import Bugger
import PillarUI
import SwiftUI
import UIKit

extension MailRedactor {
    /// The mark Bugger paints black in a bug report's screenshot. Bugger 2.1.0 paints every marked view that is in a
    /// window, without checking what covers it: `redactedMail()` and `mailIsCovered`, in `PillarUI`, hold the mark back
    /// while a sheet covers the mail.
    static let bugger = MailRedactor { AnyView(BuggerMark()) }
}

/// Bugger's own mark (`buggerRedacted()`), except that it also covers mail UIKit is moving.
private struct BuggerMark: UIViewRepresentable {
    func makeUIView(context: Context) -> MarkView {
        let view = MarkView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        BuggerScreenCapture.redact(view)
        return view
    }

    func updateUIView(_ view: MarkView, context: Context) {}

    static func dismantleUIView(_ view: MarkView, coordinator: ()) {
        BuggerScreenCapture.unredact(view)
    }

    /// Bugger asks a marked view for its place with `convert(_:to:)`, and UIKit answers with where its animation ends.
    /// A sheet sliding away or a thread being popped would be painted black past the screen's edge, with its mail still
    /// showing on the screen. So while it moves, this view answers with its whole way: from the window's edge behind it
    /// to where it is going. Not only from where it shows now: the shot can hold a frame a little older than that.
    final class MarkView: UIView {
        override func convert(_ rect: CGRect, to view: UIView?) -> CGRect {
            let end = super.convert(rect, to: view)
            guard let target = view ?? window, let shownLayer = layer.presentation(),
                  let shownTarget = target.layer.presentation() else { return end }
            let now = shownLayer.convert(rect, to: shownTarget)
            let bounds = target.bounds
            // Each edge on its own, so a view that grows or shrinks is covered too. A tenth of a point is rounding.
            func low(_ now: CGFloat, _ end: CGFloat, _ limit: CGFloat) -> CGFloat {
                now < end - 0.1 ? min(now, limit) : end
            }
            func high(_ now: CGFloat, _ end: CGFloat, _ limit: CGFloat) -> CGFloat {
                now > end + 0.1 ? max(now, limit) : end
            }
            let x = low(now.minX, end.minX, bounds.minX), y = low(now.minY, end.minY, bounds.minY)
            return CGRect(x: x, y: y, width: high(now.maxX, end.maxX, bounds.maxX) - x,
                          height: high(now.maxY, end.maxY, bounds.maxY) - y)
        }
    }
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
