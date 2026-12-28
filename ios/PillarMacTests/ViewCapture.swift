import AppKit
import SwiftUI
import Testing

/// Draws `view` as it shows in a window, in the light or the dark appearance, and attaches it to the test as
/// `<name>.png`. `scripts/test-mac` also puts it in `ios/build/mac-captures`. The view draws itself into the image, in a
/// window that is never on screen, so this needs no screen recording permission and shows nothing of anyone's desktop.
///
/// Put only fixture mail in a view given to this: captures go in pull requests, and the repo is public.
@MainActor
@discardableResult
func capture(
    _ view: some View, named name: String, size: CGSize, appearance: NSAppearance.Name = .aqua
) throws -> NSBitmapImageRep {
    let host = NSHostingView(rootView: view)
    host.frame = CGRect(origin: .zero, size: size)
    let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.appearance = NSAppearance(named: appearance)
    window.contentView = host
    defer { window.close() }
    host.layoutSubtreeIfNeeded()

    let image = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
    host.cacheDisplay(in: host.bounds, to: image)
    let png = try #require(image.representation(using: .png, properties: [:]))
    Attachment.record(png, named: "\(name).png")
    // The sandbox lets the app write only in its own container, so scripts/test-mac hands it an open file.
    if let descriptor = ProcessInfo.processInfo.environment["PILLAR_CAPTURES_FD"].flatMap(Int32.init) {
        let line = Data("\(name) \(png.base64EncodedString())\n".utf8)
        try FileHandle(fileDescriptor: descriptor).write(contentsOf: line)
    }
    return image
}
