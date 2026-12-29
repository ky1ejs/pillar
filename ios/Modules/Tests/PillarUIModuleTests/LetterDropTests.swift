import CoreGraphics
import Testing
@testable import PillarUI

struct LetterDropTests {
    @Test func theLetterStartsAboveTheBoxAndTilted() {
        let start = LetterDrop.at(0)
        #expect(start.letterTop == LetterDrop.startTop)
        #expect(start.tilt == LetterDrop.startTilt)
        #expect(start.squash == 1)
    }

    @Test func theLetterFallsFasterAsItGoes() {
        let tops = stride(from: 0.0, to: LetterDrop.fall, by: 0.05).compactMap { LetterDrop.at($0).letterTop }
        #expect(tops.count > 5)
        let steps = zip(tops.dropFirst(), tops).map { $0 - $1 }
        #expect(steps.allSatisfy { $0 > 0 })
        #expect(zip(steps.dropFirst(), steps).allSatisfy { $0 >= $1 })
    }

    @Test func theLetterIsInTheBoxWhenTheFallEnds() throws {
        let last = try #require(LetterDrop.at(LetterDrop.fall - 0.001).letterTop)
        #expect(last > PillarMarkDrawing.slotLine)
        #expect(LetterDrop.at(LetterDrop.fall).letterTop == nil)
    }

    @Test func theBoxBouncesThenRests() {
        let middle = LetterDrop.at(LetterDrop.fall + LetterDrop.bounce / 2)
        #expect(abs(middle.squash - (1 - LetterDrop.squashDepth)) < 0.001)
        #expect(LetterDrop.at(LetterDrop.fall + LetterDrop.bounce + 0.01) == .rest)
    }

    @Test func itLoops() {
        for t in [0.0, 0.2, 0.6, 1.0] {
            #expect(close(LetterDrop.at(t + LetterDrop.period), LetterDrop.at(t)))
        }
        #expect(LetterDrop.at(-1) == LetterDrop.at(0))
    }

    /// Equal but for floating-point rounding, which the loop's remainder brings in.
    private func close(_ a: LetterDrop, _ b: LetterDrop) -> Bool {
        let tops: Bool = switch (a.letterTop, b.letterTop) {
        case (nil, nil): true
        case let (a?, b?): abs(a - b) < 0.001
        default: false
        }
        return tops && abs(a.letterOpacity - b.letterOpacity) < 0.001 && abs(a.tilt - b.tilt) < 0.001
            && abs(a.squash - b.squash) < 0.001
    }
}
