import CoreGraphics
@testable import Pillar
import Testing
import UIKit

struct InboxSwipeTests {
    enum Ending: CaseIterable { case release, interruption, reset }

    private final class FixtureTouch: UITouch {
        var point = CGPoint(x: 180, y: 22)
        var time: TimeInterval = 0
        override var timestamp: TimeInterval { time }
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
        touch.point.x = 180 + direction * 100
        touch.time = 0.05
        recognizer.touchesMoved([touch], with: event)
        #expect(feedback.isArmed)
        #expect(recorder.requests == [.light])

        touch.point.x = 180 + direction * 90
        touch.time = 0.5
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
            (108, 70, false),
            (109, 135, false),
            (107, 135, false),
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
    func armingTracksTheNormalThreshold(width: CGFloat, direction: CGFloat) {
        var arming = InboxSwipe.Arming(timestamp: 0)
        let threshold = width * 0.30
        let short = arming.update(horizontalTravel: direction * (threshold - 1), rowWidth: width, timestamp: 1)
        let long = arming.update(horizontalTravel: direction * threshold, rowWidth: width, timestamp: 2)
        let empty = arming.update(horizontalTravel: direction * threshold, rowWidth: 0, timestamp: 3)
        #expect(!short)
        #expect(long)
        #expect(!empty)
    }

    @Test(arguments: [CGFloat(320), 430], [CGFloat(-1), 1])
    func fastArmingRequiresOutwardTravelAndKeepsItsDistanceFloor(width: CGFloat, direction: CGFloat) {
        var arming = InboxSwipe.Arming(timestamp: 0)
        let floor = width * 0.26
        let samples: [(travel: CGFloat, time: TimeInterval, armed: Bool)] = [
            (floor - 12, 0.01, false),
            (floor, 0.06, true),
            (floor, 1, true),
            (floor - 1, 1.01, false),
            (floor, 1.05, false),
            (floor + 12, 1.06, true),
            (floor, 1.07, true),
            (-floor, 2, false),
        ]
        for sample in samples {
            let armed = arming.update(horizontalTravel: direction * sample.travel, rowWidth: width,
                                      timestamp: sample.time)
            #expect(armed == sample.armed, "Travel \(sample.travel) at t=\(sample.time)")
        }
    }

    @Test(arguments: [CGFloat(-1), 1], [false, true])
    func pauseOrReversalBeforeTheFloorClearsFastEligibility(direction: CGFloat, reverse: Bool) {
        var arming = InboxSwipe.Arming(timestamp: 0)
        let fast = arming.update(horizontalTravel: direction * 92, rowWidth: 360, timestamp: 0.02)
        let intermediate = arming.update(horizontalTravel: direction * (reverse ? 90 : 92), rowWidth: 360,
                                         timestamp: reverse ? 0.04 : 0.2)
        let crossing = arming.update(horizontalTravel: direction * 95, rowWidth: 360,
                                     timestamp: reverse ? 0.06 : 0.24)
        #expect(!fast)
        #expect(!intermediate)
        #expect(!crossing)
    }

    @MainActor
    @Test(arguments: [CGFloat(-1), 1])
    func fastSwipeRearmsAndCommitsAfterPausing(direction: CGFloat) {
        let row = RowTouchView(frame: CGRect(x: 0, y: 0, width: 360, height: 44))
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

        for (travel, time): (CGFloat, TimeInterval) in [(100, 0.05), (90, 0.1), (100, 0.11)] {
            touch.point.x = 180 + direction * travel
            touch.time = time
            recognizer.touchesMoved([touch], with: event)
        }

        touch.time = 1
        recognizer.touchesEnded([touch], with: event)
        guard case let .swipe(offset, width) = result else {
            Issue.record("A pause above the fast threshold should keep the swipe armed")
            return
        }
        #expect(offset == direction * 100)
        #expect(width == 360)
        #expect(recorder.requests == [.light, .soft, .light])
    }
}
