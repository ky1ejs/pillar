import CoreGraphics
@testable import Pillar
import Testing

struct InboxSwipeTests {
    @Test(arguments: [CGFloat(320), 430], [CGFloat(-1), 1])
    func armingTracksTheFingerInEitherDirection(width: CGFloat, direction: CGFloat) {
        let threshold = width / 3
        #expect(!InboxSwipe.isArmed(CGVector(dx: direction * (threshold - 1), dy: 0), rowWidth: width))
        #expect(InboxSwipe.isArmed(CGVector(dx: direction * threshold, dy: 0), rowWidth: width))
        #expect(!InboxSwipe.isArmed(CGVector(dx: direction * (threshold - 1), dy: 0), rowWidth: width))
        #expect(!InboxSwipe.isArmed(CGVector(dx: direction * threshold, dy: threshold), rowWidth: width))
    }

    @Test(arguments: [CGFloat(-1), 1])
    func feedbackFiresOnlyOnFirstArmingOfEachGesture(direction: CGFloat) {
        let width: CGFloat = 360
        var feedback = InboxSwipe.Feedback()
        let samples: [(CGFloat, CGFloat, Bool)] = [
            (100.0, 0.0, false),   // Short drag.
            (140.0, 80.0, false),  // Too vertical.
            (120.0, 0.0, true),    // First arming at one third.
            (150.0, 0.0, false),   // Still armed.
            (100.0, 0.0, false),   // Reversed below threshold.
            (130.0, 0.0, false),   // Armed again within the same gesture.
        ]
        for (dx, dy, expectedPulse) in samples {
            let movement = CGVector(dx: direction * dx, dy: dy)
            let armed = InboxSwipe.isArmed(movement, rowWidth: width)
            let playsFeedback = feedback.shouldPlay(isArmed: armed)
            #expect(playsFeedback == expectedPulse)
        }

        var nextGesture = InboxSwipe.Feedback()
        let armed = InboxSwipe.isArmed(CGVector(dx: direction * 120, dy: 0), rowWidth: width)
        let playsFeedback = nextGesture.shouldPlay(isArmed: armed)
        #expect(playsFeedback)
    }
}
