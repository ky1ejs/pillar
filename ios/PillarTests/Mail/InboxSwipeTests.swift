import CoreGraphics
@testable import Pillar
import Testing
import UIKit

struct InboxSwipeTests {
    @Test(arguments: [CGFloat(320), 430], [CGFloat(-1), 1])
    func armingTracksTheFingerInEitherDirection(width: CGFloat, direction: CGFloat) {
        let threshold = width / 3
        #expect(!InboxSwipe.isArmed(CGVector(dx: direction * (threshold - 1), dy: 0), rowWidth: width))
        #expect(InboxSwipe.isArmed(CGVector(dx: direction * threshold, dy: 0), rowWidth: width))
        #expect(!InboxSwipe.isArmed(CGVector(dx: direction * (threshold - 1), dy: 0), rowWidth: width))
        #expect(!InboxSwipe.isArmed(CGVector(dx: direction * threshold, dy: threshold), rowWidth: width))
    }

    @MainActor
    @Test(arguments: [CGFloat(-1), 1], [false, true])
    func feedbackFiresOnEachArmingWithinOneGesture(direction: CGFloat, releaseArmed: Bool) {
        let width: CGFloat = 360
        var feedback = InboxSwipe.Feedback()
        let recorder = RecordingInboxSwipeFeedback()
        let samples: [(dx: CGFloat, dy: CGFloat, armed: Bool, impacts: Int)] = [
            (100, 0, false, 0),
            (140, 80, false, 0),
            (120, 0, true, 1),
            (150, 0, true, 1),
            (100, 0, false, 1),
            (130, 0, true, 2),
            (145, 0, true, 2),
        ]
        for sample in samples {
            let movement = CGVector(dx: direction * sample.dx, dy: sample.dy)
            let armed = InboxSwipe.isArmed(movement, rowWidth: width)
            feedback.update(isArmed: armed, using: recorder)
            #expect(feedback.isArmed == sample.armed)
            #expect(recorder.requests == Array(repeating: .light, count: sample.impacts))
        }

        // The recognizer commits only when the final movement qualifies, even after two impacts.
        let finalMovement = CGVector(dx: direction * (releaseArmed ? 130 : 105), dy: 0)
        let canCommit = InboxSwipe.isArmed(finalMovement, rowWidth: width)
        #expect(canCommit == releaseArmed)
        feedback.update(isArmed: canCommit, using: recorder)
        #expect(recorder.requests == [.light, .light])
    }
}
