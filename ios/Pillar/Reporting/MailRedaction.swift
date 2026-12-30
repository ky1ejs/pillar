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

/// As Bugger's own `buggerRedacted()`, but it also covers mail that UIKit is moving or fading.
private struct BuggerMark: UIViewRepresentable {
    func makeUIView(context: Context) -> MarkView { MarkView() }

    func updateUIView(_ view: MarkView, context: Context) {}

    static func dismantleUIView(_ view: MarkView, coordinator: ()) {
        BuggerScreenCapture.unredact(view.standIn)
    }

    /// The clear view behind the mail.
    final class MarkView: UIView {
        private(set) lazy var standIn = StandIn(mark: self)

        init() {
            super.init(frame: .zero)
            isUserInteractionEnabled = false
            // Bugger holds it weakly.
            BuggerScreenCapture.redact(standIn)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
    }

    /// What Bugger asks, in place of the mark: whether it is in a window and not hidden, and where. UIKit answers both
    /// for where an animation ends. A sheet sliding away or a thread being popped is already past the screen's edge, and
    /// one fading out is already clear, so Bugger left it unpainted with its mail still on the screen. This view is in
    /// no window itself, and answers for what shows.
    final class StandIn: UIView {
        private weak var mark: UIView?

        init(mark: UIView) {
            self.mark = mark
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        /// The mark's window, or nil once nothing of the mark shows.
        override var window: UIWindow? {
            var view = mark
            while let current = view {
                if current.isHidden { return nil }
                if current.alpha == 0, (current.layer.presentation()?.opacity ?? 0) == 0 { return nil }
                view = current.superview
            }
            return mark?.window
        }

        /// The mark's place, whatever `rect` is. While it moves, its whole way: from the window's edge behind it to where
        /// it is going. Not only from where it shows now: the shot can hold a frame a little older than that.
        override func convert(_ rect: CGRect, to view: UIView?) -> CGRect {
            guard let mark else { return .null }
            let end = mark.convert(mark.bounds, to: view)
            guard let target = view ?? mark.window, let shown = mark.layer.presentation(),
                  let shownTarget = target.layer.presentation() else { return end }
            let now = shown.convert(shown.bounds, to: shownTarget)
            let edges = target.bounds
            // Each edge on its own, so a view that grows or shrinks is covered too. A tenth of a point is rounding.
            let left = now.minX < end.minX - 0.1 ? min(now.minX, edges.minX) : end.minX
            let top = now.minY < end.minY - 0.1 ? min(now.minY, edges.minY) : end.minY
            let right = now.maxX > end.maxX + 0.1 ? max(now.maxX, edges.maxX) : end.maxX
            let bottom = now.maxY > end.maxY + 0.1 ? max(now.maxY, edges.maxY) : end.maxY
            return CGRect(x: left, y: top, width: right - left, height: bottom - top)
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
