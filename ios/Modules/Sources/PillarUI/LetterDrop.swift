import CoreGraphics
import Foundation

/// Where the posting animation is at a moment of its loop: a letter falls into the pillar box's slot, the box gives
/// a small bounce, then it rests before the next letter. Lengths are in the mark's units (`PillarMarkDrawing`).
struct LetterDrop: Equatable {
    /// How long the letter takes to fall into the slot. The splash waits for the first letter to be in.
    static let fall: TimeInterval = 0.5
    static let bounce: TimeInterval = 0.3
    static let period: TimeInterval = 1.4
    /// The letter's top edge when it appears, above the cap.
    static let startTop: CGFloat = -60
    /// Its top edge when the fall ends: just past the slot line, so all of it is inside the box.
    static let endTop: CGFloat = PillarMarkDrawing.slotLine + 2
    static let startTilt: Double = -10
    /// How far the box squashes at the bottom of its bounce.
    static let squashDepth: CGFloat = 0.06

    /// The letter's top edge, or nil when no letter shows.
    var letterTop: CGFloat?
    var letterOpacity: Double
    /// The letter's rotation, in degrees.
    var tilt: Double
    /// The box's height as a share of its resting height, about its base.
    var squash: CGFloat

    static let rest = LetterDrop(letterTop: nil, letterOpacity: 0, tilt: 0, squash: 1)

    /// The frame `elapsed` seconds after the animation started. It loops every `period`.
    static func at(_ elapsed: TimeInterval) -> LetterDrop {
        let t = max(0, elapsed).truncatingRemainder(dividingBy: period)
        if t < fall {
            let progress = t / fall
            // Ease in, as a dropped letter speeds up.
            let top = startTop + (endTop - startTop) * CGFloat(progress * progress)
            return LetterDrop(
                letterTop: top,
                letterOpacity: min(1, t / 0.08),
                tilt: startTilt * (1 - min(1, progress / 0.8)),
                squash: 1
            )
        }
        if t < fall + bounce {
            let progress = (t - fall) / bounce
            return LetterDrop(
                letterTop: nil, letterOpacity: 0, tilt: 0, squash: 1 - squashDepth * CGFloat(sin(.pi * progress))
            )
        }
        return rest
    }
}
