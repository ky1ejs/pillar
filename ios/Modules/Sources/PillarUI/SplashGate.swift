import Foundation

/// When the splash may leave once the sign-in has started: not while a letter is mid-fall, and not before the
/// first letter is in, so the animation is never cut off.
public enum SplashGate {
    /// How long to wait, `elapsed` seconds into the letter loop, before the splash goes. 0 means now. With the
    /// animation off there is no letter to wait for.
    public static func wait(after elapsed: TimeInterval, animates: Bool) -> TimeInterval {
        guard animates else { return 0 }
        let elapsed = max(0, elapsed)
        let phase = elapsed.truncatingRemainder(dividingBy: LetterDrop.period)
        return phase < LetterDrop.fall ? LetterDrop.fall - phase : 0
    }
}
