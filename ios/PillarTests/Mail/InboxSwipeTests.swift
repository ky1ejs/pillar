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

    @MainActor
    @Test(arguments: [CGFloat(-1), 1], [CGFloat(-1), 1])
    func horizontalIntentSurvivesInitialJitterAndLaterVerticalDrift(direction: CGFloat, vertical: CGFloat) {
        let scroll = UIScrollView()
        let row = RowTouchView(frame: CGRect(x: 0, y: 0, width: 360, height: 44))
        scroll.addSubview(row)
        let recognizer = RowTouchRecognizer()
        row.addGestureRecognizer(recognizer)
        let recorder = RecordingInboxSwipeFeedback()
        var feedback = InboxSwipe.Feedback()
        var result: RowTouchResult?
        recognizer.onBegin = { true }
        recognizer.onSwipe = { _, armed in feedback.update(isArmed: armed, using: recorder); return true }
        recognizer.onFinish = { result = $0 }
        let touch = FixtureTouch()
        let event = UIEvent()
        recognizer.touchesBegan([touch], with: event)
        let samples: [(x: CGFloat, y: CGFloat, panEnabled: Bool)] = [
            (1, 5, true),
            (8, 9, true),
            (14, 9, false),
            (120, 70, false),
            (121, 135, false),
            (119, 135, false),
            (130, 135, false),
        ]
        for sample in samples {
            touch.point = CGPoint(x: 180 + direction * sample.x, y: 22 + vertical * sample.y)
            recognizer.touchesMoved([touch], with: event)
            #expect(scroll.panGestureRecognizer.isEnabled == sample.panEnabled)
        }

        recognizer.touchesEnded([touch], with: event)
        guard case let .swipe(offset, width) = result else {
            Issue.record("A locked swipe should commit after vertical drift")
            return
        }
        #expect(offset == direction * 130)
        #expect(width == 360)
        #expect(recorder.requests == [.light, .soft, .light])
        #expect(scroll.panGestureRecognizer.isEnabled)
    }

    @MainActor
    @Test(arguments: [CGPoint(x: 1, y: 14), CGPoint(x: 13, y: 13)])
    func yieldingToScrollStaysCancelledIfTheFingerTurnsHorizontal(firstMove: CGPoint) {
        let scroll = UIScrollView()
        let row = RowTouchView(frame: CGRect(x: 0, y: 0, width: 360, height: 44))
        scroll.addSubview(row)
        let recognizer = RowTouchRecognizer()
        row.addGestureRecognizer(recognizer)
        var result: RowTouchResult?
        recognizer.onBegin = { true }
        recognizer.onSwipe = { _, _ in Issue.record("The drag was already yielded to scroll"); return true }
        recognizer.onFinish = { result = $0 }
        let touch = FixtureTouch()
        let event = UIEvent()
        recognizer.touchesBegan([touch], with: event)
        touch.point = CGPoint(x: 180 + firstMove.x, y: 22 + firstMove.y)
        recognizer.touchesMoved([touch], with: event)
        touch.point.x = 320
        recognizer.touchesMoved([touch], with: event)
        recognizer.touchesEnded([touch], with: event)

        guard case .cancelled = result else {
            Issue.record("A vertical or ambiguous drag should cancel")
            return
        }
        #expect(scroll.panGestureRecognizer.isEnabled)
    }

    @Test(arguments: [CGFloat(320), 430], [CGFloat(-1), 1])
    func armingTracksHorizontalTravelInEitherDirection(width: CGFloat, direction: CGFloat) {
        let threshold = width / 3
        #expect(!InboxSwipe.isArmed(horizontalTravel: direction * (threshold - 1), rowWidth: width))
        #expect(InboxSwipe.isArmed(horizontalTravel: direction * threshold, rowWidth: width))
        #expect(!InboxSwipe.isArmed(horizontalTravel: direction * threshold, rowWidth: 0))
    }
}
