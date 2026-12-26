import CoreGraphics
@testable import Pillar
import Testing
import UIKit

struct InboxSwipeTests {
    enum Ending: CaseIterable { case release, interruption, reset }

    private final class FixtureTouch: UITouch {
        var point = CGPoint(x: 180, y: 22)
        override func location(in view: UIView?) -> CGPoint { point }
    }

    @MainActor
    @Test(arguments: [CGFloat(-1), 1], Ending.allCases)
    func endingAnArmedSwipeStaysSilent(direction: CGFloat, ending: Ending) {
        let row = RowTouchView(frame: CGRect(x: 0, y: 0, width: 360, height: 44))
        let recognizer = RowTouchRecognizer()
        row.addGestureRecognizer(recognizer)
        let recorder = RecordingInboxSwipeFeedback()
        var feedback = InboxSwipe.Feedback()
        var cancellations = 0
        recognizer.onBegin = { true }
        recognizer.onSwipe = { _, armed in feedback.update(isArmed: armed, using: recorder); return true }
        recognizer.onFinish = { if case .cancelled = $0 { cancellations += 1 } }
        let touch = FixtureTouch()
        let event = UIEvent()
        recognizer.touchesBegan([touch], with: event)
        touch.point.x = 180 + direction * 140
        recognizer.touchesMoved([touch], with: event)
        #expect(feedback.isArmed)
        #expect(recorder.requests == [.light])

        touch.point.x = 180 + direction * 100
        switch ending {
        case .release: recognizer.touchesEnded([touch], with: event)
        case .interruption: recognizer.touchesCancelled([touch], with: event)
        case .reset: recognizer.reset()
        }
        #expect(cancellations == 1)
        #expect(recorder.requests == [.light])
    }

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
    func feedbackFiresOnEachTransitionWithinOneGesture(direction: CGFloat, releaseArmed: Bool) {
        let width: CGFloat = 360
        var feedback = InboxSwipe.Feedback()
        let recorder = RecordingInboxSwipeFeedback()
        let samples: [(dx: CGFloat, dy: CGFloat, armed: Bool, requests: [UIImpactFeedbackGenerator.FeedbackStyle])] = [
            (100, 0, false, []),
            (140, 80, false, []),
            (120, 0, true, [.light]),
            (150, 0, true, [.light]),
            (100, 0, false, [.light, .soft]),
            (95, 0, false, [.light, .soft]),
            (130, 0, true, [.light, .soft, .light]),
            (145, 0, true, [.light, .soft, .light]),
            (145, 75, false, [.light, .soft, .light, .soft]),
            (95, 0, false, [.light, .soft, .light, .soft]),
        ]
        for sample in samples {
            let movement = CGVector(dx: direction * sample.dx, dy: sample.dy)
            let armed = InboxSwipe.isArmed(movement, rowWidth: width)
            feedback.update(isArmed: armed, using: recorder)
            #expect(feedback.isArmed == sample.armed)
            #expect(recorder.requests == sample.requests)
        }

        // The recognizer reports a final sample only when the release qualifies.
        let finalMovement = CGVector(dx: direction * (releaseArmed ? 130 : 105), dy: 0)
        let canCommit = InboxSwipe.isArmed(finalMovement, rowWidth: width)
        #expect(canCommit == releaseArmed)
        if canCommit { feedback.update(isArmed: true, using: recorder) }
        #expect(recorder.requests == [.light, .soft, .light, .soft] + (releaseArmed ? [.light] : []))
    }
}
