import Bugger
import PillarUI
import SwiftUI
import UIKit

extension View {
    /// For a sheet over mail that nothing shows through. Calls `onChange(true)` once the sheet this view is in has
    /// finished appearing, and `onChange(false)` as soon as it starts to go: set `mailIsCovered` from it, so the mail's own
    /// black isn't painted over the sheet. A sheet hides only the mail behind it, so what shows around it is black in a
    /// bug report's screenshot, and the whole window is while the sheet moves or has a dialog, a menu or the like over it
    /// (`CoveringSheet`, decision 0194).
    func onSheetCovering(_ onChange: @escaping @MainActor (Bool) -> Void) -> some View {
        background(SheetReader(onChange: onChange))
    }
}

private struct SheetReader: UIViewControllerRepresentable {
    let onChange: @MainActor (Bool) -> Void

    func makeUIViewController(context: Context) -> CoveringSheet { CoveringSheet() }

    func updateUIViewController(_ controller: CoveringSheet, context: Context) {
        controller.onChange = onChange
        controller.isRedacting = context.environment.mailRedactor != nil
    }
}

/// A view controller inside a sheet over mail. UIKit tells it when the sheet comes and goes, and it answers for the
/// black around the sheet: above it on an iPhone, on both sides of it on an open iPhone Duo, and past its rounded corners.
private final class CoveringSheet: UIViewController {
    /// The sheets on the screen with one of these in them.
    private static let sheets = NSHashTable<UIViewController>.weakObjects()

    var onChange: (@MainActor (Bool) -> Void)?
    /// Whether the app has its `MailRedactor` here. Without one the mail has no black either.
    var isRedacting = false
    /// False from when the sheet starts to go, or to come, until it has come.
    private var hasAppeared = false
    private weak var sheet: UIViewController?
    /// Bugger paints one rectangle for each view it holds, and holds them weakly.
    private var standIns: [StandIn] = []
    private var answer: [CGRect]?

    override func viewDidLoad() {
        super.viewDidLoad()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        standIns = (0..<Self.mostParts).map { StandIn(sheet: self, index: $0) }
        standIns.forEach(BuggerScreenCapture.redact)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        var top: UIViewController = self
        while let parent = top.parent { top = parent }
        sheet = top
        Self.sheets.add(top)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        hasAppeared = true
        onChange?(true)
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        hasAppeared = false
        onChange?(false)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if let sheet { Self.sheets.remove(sheet) }
        sheet = nil
    }

    /// What to paint black, in the window. The answer holds until the main queue's next turn, so every stand-in answers
    /// for the same moment, and the work is done once.
    private var parts: [CGRect] {
        if let answer { return answer }
        let parts = partsNow()
        answer = parts
        DispatchQueue.main.async { [weak self] in self?.answer = nil }
        return parts
    }

    /// What shows around the sheet while it is still and on top, or all of the window otherwise. While it moves, the shot
    /// can hold a frame a little older than the sheet's place. Anything else over it, such as a dialog, an alert, a menu, a
    /// popover or the photo picker, can spread the mail's colour through its glass, or have iOS move the sheet in one step.
    /// A menu still shows for a while after the sheet stops presenting it, so its view must have left the window too.
    /// A second such sheet over this one answers for both.
    private func partsNow() -> [CGRect] {
        guard isRedacting, let sheet, let window = view.window else { return [] }
        var above = sheet.presentedViewController
        while let current = above {
            if Self.sheets.contains(current) { return [] }
            above = current.presentedViewController
        }
        guard hasAppeared, sheet.transitionCoordinator == nil, let panel = sheet.presentationController?.presentedView,
              sheet.presentedViewController == nil, window.subviews.last.map(panel.isDescendant(of:)) == true,
              !Self.isDragged(panel), let shown = panel.layer.presentation(), let shownWindow = window.layer.presentation(), shown.opacity == 1
        else { return [window.bounds] }
        let frame = panel.convert(panel.bounds, to: window)
        let now = shown.convert(shown.bounds, to: shownWindow)
        guard abs(now.minX - frame.minX) < 0.1, abs(now.maxX - frame.maxX) < 0.1,
              abs(now.minY - frame.minY) < 0.1, abs(now.maxY - frame.maxY) < 0.1 else { return [window.bounds] }
        return Self.around(frame, in: window.bounds, corners: Corners(
            topLeft: panel.effectiveRadius(corner: .topLeft), topRight: panel.effectiveRadius(corner: .topRight),
            bottomLeft: panel.effectiveRadius(corner: .bottomLeft), bottomRight: panel.effectiveRadius(corner: .bottomRight)))
    }

    /// Whether a finger drags `view` or anything in it. It moves a sheet that refuses to be dismissed, such as compose with
    /// a draft, by the sheet itself or by a list at its top, and UIKit tells the sheet's controllers nothing.
    private static func isDragged(_ view: UIView) -> Bool {
        view.gestureRecognizers?.contains { $0 is UIPanGestureRecognizer && ($0.state == .began || $0.state == .changed) } == true
            || view.subviews.contains(where: isDragged)
    }

    private struct Corners {
        let topLeft: CGFloat, topRight: CGFloat, bottomLeft: CGFloat, bottomRight: CGFloat
    }

    /// The rectangles of `window` around a sheet at `frame`: above and below it, and on both sides of it, in steps along
    /// its corners. Each edge is on a whole point, so no pixel is only partly black, and a point inside the sheet, whose
    /// rim is a blend with what is behind it. Where the sheet ends with the window, nothing of its straight edge is black.
    private static func around(_ frame: CGRect, in window: CGRect, corners: Corners) -> [CGRect] {
        let minX = frame.minX.rounded(.up) + 1, maxX = frame.maxX.rounded(.down) - 1
        let minY = frame.minY.rounded(.up) + 1, maxY = frame.maxY.rounded(.down) - 1
        let left = frame.minX > window.minX ? minX : window.minX, right = frame.maxX < window.maxX ? maxX : window.maxX
        let top = frame.minY > window.minY ? minY : window.minY, bottom = frame.maxY < window.maxY ? maxY : window.maxY
        var edges: Set<CGFloat> = [top, bottom]
        for step in corner {
            for radius in [corners.topLeft, corners.topRight] { edges.insert(minY + (step.depth * radius).rounded(.up)) }
            for radius in [corners.bottomLeft, corners.bottomRight] {
                edges.insert(maxY - (step.depth * radius).rounded(.up))
            }
        }
        let rows = edges.filter { $0 >= top && $0 <= bottom }.sorted()
        var parts = [
            CGRect(x: window.minX, y: window.minY, width: window.width, height: top - window.minY),
            CGRect(x: window.minX, y: bottom, width: window.width, height: window.maxY - bottom),
        ]
        for (upper, lower) in zip(rows, rows.dropFirst()) {
            let start = max(left, minX + inset(corners.topLeft, at: upper - minY), minX + inset(corners.bottomLeft, at: maxY - lower))
            let end = min(right, maxX - inset(corners.topRight, at: upper - minY), maxX - inset(corners.bottomRight, at: maxY - lower))
            parts.append(CGRect(x: window.minX, y: upper, width: start - window.minX, height: lower - upper))
            parts.append(CGRect(x: end, y: upper, width: window.maxX - end, height: lower - upper))
        }
        return parts.filter { $0.width > 0 && $0.height > 0 }
    }

    /// The most that `around` returns: two, and two for each row between 13 steps of four corners and the two edges.
    private static let mostParts = 2 + 2 * (4 * 13 + 1)

    /// Points on the curve of a continuous corner of radius 1, as `UIBezierPath(roundedRect:cornerRadius:)` draws it: how
    /// far in from the side the sheet starts, at each depth from its top or bottom edge. Each point's inset holds until
    /// the next, so the steps leave nothing that shows past the curve unpainted.
    private static let corner: [(depth: CGFloat, inset: CGFloat)] = [
        (0, 1.529), (0.004, 1.113), (0.016, 0.925), (0.03, 0.82), (0.065, 0.665), (0.11, 0.549), (0.165, 0.45),
        (0.291, 0.293), (0.448, 0.166), (0.631, 0.075), (0.859, 0.024), (1.093, 0.005), (1.529, 0),
    ]

    /// How far in from the side a corner of `radius` starts at `depth`, or minus infinity past the corner.
    private static func inset(_ radius: CGFloat, at depth: CGFloat) -> CGFloat {
        let step = corner.last { $0.depth * radius <= depth } ?? corner[0]
        return step.inset * radius > 0 ? (step.inset * radius).rounded(.up) : -.infinity
    }

    /// What Bugger asks: whether it is in a window and not hidden, and where. This view is in none itself, and answers
    /// for the part at its index, if there are that many.
    private final class StandIn: UIView {
        private weak var sheet: CoveringSheet?
        private let index: Int

        init(sheet: CoveringSheet, index: Int) {
            self.sheet = sheet
            self.index = index
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        override var window: UIWindow? {
            guard let sheet, index < sheet.parts.count else { return nil }
            return sheet.viewIfLoaded?.window
        }

        /// The part's place in the sheet's window, the one Bugger asks for, whatever `rect` is.
        override func convert(_ rect: CGRect, to view: UIView?) -> CGRect {
            guard let sheet, index < sheet.parts.count else { return .null }
            return sheet.parts[index]
        }
    }
}
