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
    @Test(arguments: [CGFloat(-1), 1], [CGFloat(40), 44, 50])
    func directionLockIsIndependentOfSampleSpacing(direction: CGFloat, angle: CGFloat) {
        checkDirectionLock(direction: direction, angle: angle, distances: [12, 18, 25])
        checkDirectionLock(direction: direction, angle: angle, distances: [25])
    }

    @MainActor
    private func checkDirectionLock(direction: CGFloat, angle: CGFloat, distances: [CGFloat]) {
        let radians = angle * .pi / 180
        let shouldSwipe = angle == 40
        let scroll = UIScrollView()
        let row = RowTouchView(frame: CGRect(x: 0, y: 0, width: 360, height: 44))
        scroll.addSubview(row)
        let recognizer = RowTouchRecognizer()
        row.addGestureRecognizer(recognizer)
        var result: RowTouchResult?
        recognizer.onBegin = { true }
        recognizer.onSwipe = { _, _ in #expect(shouldSwipe); return true }
        recognizer.onFinish = { result = $0 }
        let touch = FixtureTouch()
        let event = UIEvent()
        recognizer.touchesBegan([touch], with: event)
        for distance in distances {
            touch.point = CGPoint(x: 180 + direction * distance * cos(radians), y: 22 + distance * sin(radians))
            recognizer.touchesMoved([touch], with: event)
        }
        #expect(scroll.panGestureRecognizer.isEnabled != shouldSwipe)
        // Turn horizontally. Only the drag that already locked may commit.
        touch.point.x = 180 + direction * 140
        recognizer.touchesMoved([touch], with: event)
        recognizer.touchesEnded([touch], with: event)

        switch result {
        case .swipe: #expect(shouldSwipe)
        case .cancelled: #expect(!shouldSwipe)
        default: Issue.record("Expected a swipe or a cancellation")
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
