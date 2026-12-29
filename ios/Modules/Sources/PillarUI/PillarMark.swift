import SwiftUI

/// The pillar box mark, still or posting letters on a loop. Its layout size is the mark's own (0.6 × `height`
/// wide). While posting, the falling letter draws in the space above it, outside that frame, so leave room there:
/// about 0.4 × `height`.
///
/// With Reduce Motion, or with Pillar's animations off (`pillarAnimates`), it stays still.
public struct PillarMark: View {
    var height: CGFloat
    var posting = false
    /// When the loop started. The splash passes the time `RootView` times its exit by; otherwise the loop starts
    /// when posting does, so it always opens with a letter appearing.
    var start: Date?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.pillarAnimates) private var pillarAnimates
    @State private var postingSince = Date.now

    private var animates: Bool { posting && pillarAnimates && !reduceMotion }

    public init(height: CGFloat, posting: Bool = false, start: Date? = nil) {
        self.height = height
        self.posting = posting
        self.start = start
    }

    public var body: some View {
        let width = height * PillarMarkDrawing.aspect
        let loopStart = start ?? postingSince
        Color.clear
            .frame(width: width, height: height)
            .overlay {
                if animates {
                    TimelineView(.animation) { timeline in
                        canvas(width: width, drop: LetterDrop.at(timeline.date.timeIntervalSince(loopStart)))
                    }
                } else {
                    canvas(width: width, drop: .rest)
                }
            }
            .onChange(of: animates) { _, animates in
                if animates { postingSince = .now }
            }
    }

    /// The canvas reaches `headroom` units above and below the mark, so it stays centred on the mark's frame.
    private func canvas(width: CGFloat, drop: LetterDrop) -> some View {
        let scale = width / PillarMarkDrawing.size.width
        return PillarMarkCanvas(drop: drop)
            .frame(width: width, height: (PillarMarkDrawing.size.height + 2 * PillarMarkDrawing.headroom) * scale)
            .allowsHitTesting(false)
    }
}

private struct PillarMarkCanvas: View {
    let drop: LetterDrop
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let palette = PillarMarkDrawing.Palette(colorScheme)
        Canvas { context, size in
            let scale = size.width / PillarMarkDrawing.size.width
            context.scaleBy(x: scale, y: scale)
            context.translateBy(x: 0, y: PillarMarkDrawing.headroom)
            PillarMarkDrawing.draw(in: &context, palette: palette, drop: drop)
        }
    }
}

/// The mark's drawing, in the 120 × 200 units of the launch image (`LaunchMark.svg`) and `docs/brand`. Kept in
/// step with them, so the splash takes over from the launch screen without a jump.
enum PillarMarkDrawing {
    static let size = CGSize(width: 120, height: 200)
    static let aspect = size.width / size.height
    /// Room above the mark for the falling letter, mirrored below it.
    static let headroom: CGFloat = 80
    /// The middle of the slot: what of the letter is below this line is inside the box.
    static let slotLine: CGFloat = 60.5
    /// The bottom of the base, which the box squashes about.
    static let baseBottom: CGFloat = 192

    struct Palette {
        let plate: Color
        let base: Color

        init(_ scheme: ColorScheme) {
            plate = scheme == .dark ? Brand.letterDim : Brand.letter
            base = scheme == .dark ? Brand.baseOnDark : Brand.ink
        }
    }

    static func draw(in context: inout GraphicsContext, palette: Palette, drop: LetterDrop) {
        var box = context
        box.translateBy(x: size.width / 2, y: baseBottom)
        box.scaleBy(x: 2 - drop.squash, y: drop.squash)
        box.translateBy(x: -size.width / 2, y: -baseBottom)
        drawBox(in: box, palette: palette)
        if let top = drop.letterTop {
            drawLetter(in: context, top: top, tilt: .degrees(drop.tilt), opacity: drop.letterOpacity)
        }
    }

    private static func drawBox(in context: GraphicsContext, palette: Palette) {
        let shading = Gradient(stops: [
            .init(color: Brand.pillarEdge, location: 0),
            .init(color: Brand.pillarRed, location: 0.5),
            .init(color: Brand.pillarEdge, location: 1),
        ])
        context.fill(
            Path(CGRect(x: 16, y: 38, width: 88, height: 114)),
            with: .linearGradient(shading, startPoint: CGPoint(x: 16, y: 0), endPoint: CGPoint(x: 104, y: 0))
        )
        context.fill(Path(CGRect(x: 16, y: 38, width: 88, height: 5)), with: .color(Brand.capShadow))

        // The cap: a flat drum, a little wider than the body, with softened top corners and a lip at its base.
        var cap = Path()
        cap.move(to: CGPoint(x: 10, y: 34))
        cap.addLine(to: CGPoint(x: 10, y: 24))
        cap.addQuadCurve(to: CGPoint(x: 22, y: 14), control: CGPoint(x: 10, y: 14))
        cap.addLine(to: CGPoint(x: 98, y: 14))
        cap.addQuadCurve(to: CGPoint(x: 110, y: 24), control: CGPoint(x: 110, y: 14))
        cap.addLine(to: CGPoint(x: 110, y: 34))
        cap.closeSubpath()
        context.fill(cap, with: .color(Brand.capRed))
        context.fill(rounded(x: 7, y: 31, width: 106, height: 7, radius: 3.5), with: .color(Brand.capRed))

        // The slot under its hood, then the plate.
        context.fill(rounded(x: 30, y: 52, width: 60, height: 5, radius: 2.5), with: .color(Brand.capRed))
        context.fill(rounded(x: 34, y: 56, width: 52, height: 9, radius: 3), with: .color(Brand.ink))
        context.fill(rounded(x: 44, y: 78, width: 32, height: 22, radius: 3), with: .color(palette.plate))

        // The black base and its foot.
        context.fill(Path(CGRect(x: 16, y: 150, width: 88, height: 36)), with: .color(palette.base))
        context.fill(rounded(x: 12, y: 184, width: 96, height: 8, radius: 2), with: .color(palette.base))
    }

    /// An envelope, 40 × 26, centred on the slot. Only what is above the slot line shows: the rest is in the box.
    private static func drawLetter(in context: GraphicsContext, top: CGFloat, tilt: Angle, opacity: Double) {
        var context = context
        context.clip(to: Path(CGRect(x: -size.width, y: -2 * headroom, width: size.width * 3, height: slotLine + 2 * headroom)))
        context.opacity = opacity
        let height: CGFloat = 26
        context.translateBy(x: size.width / 2, y: top + height / 2)
        context.rotate(by: tilt)
        let envelope = rounded(x: -20, y: -height / 2, width: 40, height: height, radius: 2)
        context.fill(envelope, with: .color(Brand.letter))
        context.stroke(envelope, with: .color(Brand.capRed), lineWidth: 1.5)
        context.fill(Path(CGRect(x: 10, y: -9, width: 7, height: 8)), with: .color(Brand.pillarRed))
        context.fill(rounded(x: -14, y: 1, width: 16, height: 2.5, radius: 1.25), with: .color(Brand.addressLine))
        context.fill(rounded(x: -14, y: 6, width: 22, height: 2.5, radius: 1.25), with: .color(Brand.addressLine))
    }

    private static func rounded(x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat, radius: CGFloat) -> Path {
        Path(roundedRect: CGRect(x: x, y: y, width: width, height: height), cornerRadius: radius)
    }
}

#if DEBUG
#Preview("Posting") {
    PillarMark(height: 96, posting: true)
        .padding(60)
        .background(Theme.background)
}
#endif
