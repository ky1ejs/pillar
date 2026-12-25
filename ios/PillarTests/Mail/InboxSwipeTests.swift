import CoreGraphics
@testable import Pillar
import Testing

struct InboxSwipeTests {
    @Test(arguments: [CGFloat(320), 430], [CGFloat(-1), 1])
    func armingTracksTheFingerInEitherDirection(width: CGFloat, direction: CGFloat) {
        let threshold = width * 0.4
        #expect(!InboxSwipe.isArmed(CGVector(dx: direction * (threshold - 1), dy: 0), rowWidth: width))
        #expect(InboxSwipe.isArmed(CGVector(dx: direction * threshold, dy: 0), rowWidth: width))
        #expect(!InboxSwipe.isArmed(CGVector(dx: direction * (threshold - 1), dy: 0), rowWidth: width))
        #expect(!InboxSwipe.isArmed(CGVector(dx: direction * threshold, dy: threshold), rowWidth: width))
    }
}
