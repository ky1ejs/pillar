import Foundation
import Testing
@testable import PillarUI

struct SplashGateTests {
    @Test func waitsForTheFirstLetterToLand() {
        #expect(abs(SplashGate.wait(after: 0, animates: true) - LetterDrop.fall) < 0.0001)
        #expect(abs(SplashGate.wait(after: 0.2, animates: true) - (LetterDrop.fall - 0.2)) < 0.0001)
    }

    @Test func goesAtOnceWhileNoLetterFalls() {
        #expect(SplashGate.wait(after: LetterDrop.fall, animates: true) == 0)
        #expect(SplashGate.wait(after: LetterDrop.fall + LetterDrop.bounce + 0.1, animates: true) == 0)
    }

    @Test func waitsForALaterLetterToLand() {
        let midFall = LetterDrop.period + 0.3
        #expect(abs(SplashGate.wait(after: midFall, animates: true) - (LetterDrop.fall - 0.3)) < 0.0001)
        // The letter the wait ends on is in the box.
        #expect(LetterDrop.at(midFall + SplashGate.wait(after: midFall, animates: true) + 0.001).letterTop == nil)
    }

    @Test func goesAtOnceWithTheAnimationOff() {
        #expect(SplashGate.wait(after: 0, animates: false) == 0)
        #expect(SplashGate.wait(after: LetterDrop.period + 0.3, animates: false) == 0)
    }
}
