import SwiftUI
import UIKit

/// On the first page of a horizontal pager, a rightward drag goes back, as it did before the pager. The system's own
/// back gesture doesn't start over a horizontal scroll view, even one that can't bounce, so this pan takes the drag
/// and calls `goBack` when it ends far or fast enough. The pager's own pan waits on it, and it begins for no other.
struct FirstPageSwipesBack: UIViewRepresentable {
    let goBack: () -> Void

    func makeUIView(context: Context) -> Finder { Finder() }

    func updateUIView(_ view: Finder, context: Context) { view.goBack = goBack }

    static func dismantleUIView(_ view: Finder, coordinator: ()) { view.detach() }

    final class Finder: UIView, UIGestureRecognizerDelegate {
        var goBack: () -> Void = {}
        private weak var pager: UIScrollView?
        private lazy var back = UIPanGestureRecognizer(target: self, action: #selector(drag))

        override func didMoveToWindow() {
            super.didMoveToWindow()
            let ancestors = sequence(first: superview, next: { $0?.superview })
            guard pager == nil, let found = ancestors.first(where: { $0 is UIScrollView }) as? UIScrollView else { return }
            pager = found
            back.delegate = self
            found.addGestureRecognizer(back)
            found.panGestureRecognizer.require(toFail: back)
        }

        /// Without its delegate the pan would take every drag from the pager, so it goes when this view does.
        func detach() {
            pager?.removeGestureRecognizer(back)
            pager = nil
        }

        @objc private func drag() {
            guard back.state == .ended, let pager else { return }
            if back.translation(in: pager).x > pager.bounds.width / 3 || back.velocity(in: pager).x > 500 { goBack() }
        }

        override func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            guard recognizer === back, let pager else { return super.gestureRecognizerShouldBegin(recognizer) }
            let velocity = back.velocity(in: pager)
            return pager.contentOffset.x <= 0 && velocity.x > abs(velocity.y)
        }
    }
}
