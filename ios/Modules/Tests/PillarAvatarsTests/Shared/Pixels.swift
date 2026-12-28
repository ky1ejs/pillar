import CoreGraphics
import SwiftUI
import Testing

/// An image's pixels, to find a colour in.
struct Pixels {
    let source: CGImage
    /// Pixels a point.
    let scale: CGFloat
    private let data: [UInt8]
    private let width: Int

    init(_ source: CGImage, scale: CGFloat) throws {
        self.source = source
        self.scale = scale
        width = source.width
        var data = [UInt8](repeating: 0, count: source.width * source.height * 4)
        let context = try #require(CGContext(
            data: &data, width: source.width, height: source.height, bitsPerComponent: 8, bytesPerRow: source.width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(source, in: CGRect(x: 0, y: 0, width: source.width, height: source.height))
        self.data = data
    }

    func count(_ color: Color) -> Int { matches(color).count }

    /// The box around the pixels in `color`, in points.
    func bounds(_ color: Color) -> CGRect? {
        let found = matches(color)
        let xs = found.map { $0 % width }, ys = found.map { $0 / width }
        guard let minX = xs.min(), let maxX = xs.max(), let minY = ys.min(), let maxY = ys.max() else { return nil }
        return CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
            .applying(CGAffineTransform(scaleX: 1 / scale, y: 1 / scale))
    }

    /// How many pixels of `box` have anything drawn on them, leaving out the circle that fills `circle` and its edge.
    /// Both are in points; what of `box` is outside the image counts for nothing.
    func drawn(in box: CGRect, outside circle: CGRect) -> Int {
        let toPixels = CGAffineTransform(scaleX: scale, y: scale)
        let box = box.applying(toPixels), circle = circle.applying(toPixels)
        let radius = max(circle.width, circle.height) / 2 + 1.5
        return (0..<data.count / 4).filter { pixel in
            let center = CGPoint(x: Double(pixel % width) + 0.5, y: Double(pixel / width) + 0.5)
            return data[pixel * 4 + 3] > 0 && box.contains(center)
                && hypot(center.x - circle.midX, center.y - circle.midY) > radius
        }.count
    }

    private func matches(_ color: Color) -> [Int] {
        let resolved = color.resolve(in: EnvironmentValues())
        let target = [resolved.red, resolved.green, resolved.blue].map { Int(($0 * 255).rounded()) }
        return (0..<data.count / 4).filter { pixel in
            data[pixel * 4 + 3] == 255 && (0..<3).allSatisfy { abs(Int(data[pixel * 4 + $0]) - target[$0]) <= 3 }
        }
    }
}
