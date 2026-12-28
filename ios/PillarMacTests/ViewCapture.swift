import AppKit
import SwiftUI
import Testing

/// Draws `view` as it shows in a window, in the light or the dark appearance, and attaches it to the test as
/// `<name>.png`. `scripts/test-mac` also puts it in `ios/build/mac-captures`. The view draws itself into the image, in a
/// window that is never on screen, so this needs no screen recording permission and shows nothing of anyone's desktop.
///
/// The image is always sRGB with two pixels to a point, whatever display the Mac has, so captures can be compared.
///
/// Put only fixture mail in a view given to this: captures go in pull requests, and the repo is public.
@MainActor
@discardableResult
func capture(
    _ view: some View, named name: String, size: CGSize, appearance: NSAppearance.Name = .aqua
) throws -> NSBitmapImageRep {
    let image = try draw(view, size: size, appearance: appearance)
    let png = try #require(image.representation(using: .png, properties: [:]))
    Attachment.record(png, named: "\(name).png")
    // The sandbox lets the app write only in its own container, so scripts/test-mac hands it an open file.
    if let descriptor = ProcessInfo.processInfo.environment["PILLAR_CAPTURES_FD"].flatMap(Int32.init) {
        let line = Data("\(name) \(png.base64EncodedString())\n".utf8)
        try FileHandle(fileDescriptor: descriptor).write(contentsOf: line)
    }
    return image
}

/// `capture`'s image of `view`, without attaching or saving it. `windowSpace` stands in for the colour space of another
/// display. `scale` is how many pixels the image and the window have to a point.
@MainActor
func draw(
    _ view: some View, size: CGSize, appearance: NSAppearance.Name, windowSpace: NSColorSpace? = nil, scale: CGFloat = 2
) throws -> NSBitmapImageRep {
    let host = NSHostingView(rootView: view)
    host.frame = CGRect(origin: .zero, size: size)
    let window = CaptureWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    window.scale = scale
    window.isReleasedWhenClosed = false
    window.appearance = NSAppearance(named: appearance)
    if let windowSpace { window.colorSpace = windowSpace }
    window.contentView = host
    defer { window.close() }
    host.layoutSubtreeIfNeeded()

    // Not bitmapImageRepForCachingDisplay: its bitmap has the window's colour space and scale, which are the display's.
    let bitmap = try #require(NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale),
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .calibratedRGB, bytesPerRow: 0, bitsPerPixel: 0
    ))
    let image = try #require(bitmap.retagging(with: .sRGB))
    image.size = size
    host.cacheDisplay(in: host.bounds, to: image)
    return image
}

/// A window at the scale it is given. SwiftUI lays out and draws text and images at its window's scale, which is otherwise that
/// of the display.
private final class CaptureWindow: NSWindow {
    var scale: CGFloat = 2

    override var backingScaleFactor: CGFloat { scale }
}
