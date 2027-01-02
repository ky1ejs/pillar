import AppKit
import SwiftUI
import Testing

/// Draws `view` as it shows in a window, in the light or the dark appearance, and attaches it to the test as
/// `<name>.png`. `scripts/test-mac` also puts it in `ios/build/mac-captures`. The view draws itself into the image, in a
/// window that is never on screen, so this needs no screen recording permission and shows nothing of anyone's desktop.
///
/// The image is always sRGB with two pixels to a point, whatever display the Mac has, so captures can be compared.
///
/// `inFront` draws it as in the window in front, and `titleBar` with its title bar and toolbar. `prepare` gets the view laid out, before it is drawn.
///
/// Put only fixture mail in a view given to this: captures go in pull requests, and the repo is public.
@MainActor
@discardableResult
func capture(
    _ view: some View, named name: String, size: CGSize, appearance: NSAppearance.Name = .aqua, inFront: Bool = false,
    titleBar: Bool = false, prepare: (NSView) throws -> Void = { _ in }
) throws -> NSBitmapImageRep {
    let image = try draw(view, size: size, appearance: appearance, inFront: inFront, titleBar: titleBar, prepare: prepare)
    try keep(image, named: name)
    return image
}

/// `capture` for a view that works as it shows, such as a window that syncs: drawn once `isReady` takes what is laid out.
@MainActor
func capture(
    _ view: some View, named name: String, size: CGSize, appearance: NSAppearance.Name, titleBar: Bool = false,
    when isReady: (NSView) -> Bool
) async throws {
    let window = makeWindow(view, size: size, appearance: appearance, inFront: titleBar, titleBar: titleBar)
    defer { window.close() }
    let content = try #require(window.contentView)
    try await eventually { isReady(content) }
    try keep(image(of: window), named: name)
}

/// What `capture` does with an image, for a test that draws its own.
@MainActor
func keep(_ image: NSBitmapImageRep, named name: String) throws {
    let png = try #require(image.representation(using: .png, properties: [:]))
    Attachment.record(png, named: "\(name).png")
    // The sandbox lets the app write only in its own container, so scripts/test-mac hands it an open file.
    if let descriptor = ProcessInfo.processInfo.environment["PILLAR_CAPTURES_FD"].flatMap(Int32.init) {
        let line = Data("\(name) \(png.base64EncodedString())\n".utf8)
        try FileHandle(fileDescriptor: descriptor).write(contentsOf: line)
    }
}

/// `capture`'s image of `view`, without attaching or saving it. `windowSpace` stands in for the colour space of another
/// display. `scale` is how many pixels the image and the window have to a point.
@MainActor
func draw(
    _ view: some View, size: CGSize, appearance: NSAppearance.Name, windowSpace: NSColorSpace? = nil, scale: CGFloat = 2,
    inFront: Bool = false, titleBar: Bool = false, prepare: (NSView) throws -> Void = { _ in }
) throws -> NSBitmapImageRep {
    let window = makeWindow(
        view, size: size, appearance: appearance, windowSpace: windowSpace, scale: scale, inFront: inFront, titleBar: titleBar)
    defer { window.close() }
    return try image(of: window, prepare: prepare)
}

@MainActor
private func makeWindow(
    _ view: some View, size: CGSize, appearance: NSAppearance.Name, windowSpace: NSColorSpace? = nil, scale: CGFloat = 2,
    inFront: Bool = false, titleBar: Bool = false
) -> CaptureWindow {
    let host = NSHostingView(rootView: view)
    host.frame = CGRect(origin: .zero, size: size)
    let window = CaptureWindow(
        contentRect: host.frame, styleMask: titleBar ? [.titled, .closable, .miniaturizable, .resizable] : [.borderless], backing: .buffered, defer: false)
    window.scale = scale
    window.inFront = inFront
    window.isReleasedWhenClosed = false
    window.appearance = NSAppearance(named: appearance)
    if let windowSpace { window.colorSpace = windowSpace }
    if titleBar {
        // A window takes its toolbar from the view that is its content.
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        return window
    }
    let background = WindowBackground(frame: host.frame)
    background.addSubview(host)
    window.contentView = background
    host.layoutSubtreeIfNeeded()
    return window
}

@MainActor
private func image(of window: CaptureWindow, prepare: (NSView) throws -> Void = { _ in }) throws -> NSBitmapImageRep {
    let content = try #require(window.contentView)
    let hasTitleBar = window.styleMask.contains(.titled)
    let host = try hasTitleBar ? content : #require(content.subviews.first)
    // The view around the content draws the title bar.
    let background = try hasTitleBar ? #require(content.superview) : content
    let (size, scale) = (background.bounds.size, window.scale)
    settleLists(in: host)
    try prepare(host)
    settleLists(in: host)
    for selection in selections(in: host) { selection.addSubview(SelectionColour(frame: selection.bounds)) }

    // Not bitmapImageRepForCachingDisplay: its bitmap has the window's colour space and scale, which are the display's.
    let bitmap = try #require(NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale),
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .calibratedRGB, bytesPerRow: 0, bitsPerPixel: 0
    ))
    let image = try #require(bitmap.retagging(with: .sRGB))
    image.size = size
    background.cacheDisplay(in: background.bounds, to: image)
    return image
}

/// A list gives its rows their final heights a turn or so of the run loop after the first layout. Waits, for up to 5 s, until
/// none has changed for 100 ms: nothing says that none will.
@MainActor
private func settleLists(in host: NSView) {
    func heights(in view: NSView) -> [CGFloat] {
        (view as? NSTableView).map { table in (0..<table.numberOfRows).map { table.rect(ofRow: $0).height } }
            ?? view.subviews.flatMap(heights)
    }
    var last = heights(in: host)
    guard !last.isEmpty else { return }
    let deadline = ContinuousClock.now + .seconds(5)
    var unchangedSince = ContinuousClock.now
    while ContinuousClock.now - unchangedSince < .milliseconds(100), ContinuousClock.now < deadline {
        RunLoop.main.run(until: .now + 0.01)
        host.layoutSubtreeIfNeeded()
        let now = heights(in: host)
        if now != last { (last, unchangedSince) = (now, .now) }
    }
}

/// The lists in `view`, from the leading edge. A SwiftUI `List` is a table view on the Mac.
@MainActor
func tables(in view: NSView) -> [NSTableView] {
    func under(_ view: NSView) -> [NSTableView] {
        (view as? NSTableView).map { [$0] } ?? view.subviews.flatMap(under)
    }
    return under(view).sorted { $0.convert(NSPoint.zero, to: nil).x < $1.convert(NSPoint.zero, to: nil).x }
}

/// The materials under the sidebar's selected rows. The system draws a material into the screen, not the view, which is
/// black in an image. It blends the text of every sidebar row into the screen too, selected or not, so in a dark image that
/// text is black, though SwiftUI resolves its colour to white.
@MainActor
private func selections(in view: NSView) -> [NSView] {
    if let effect = view as? NSVisualEffectView, effect.material == .selection { return [effect] }
    return view.subviews.flatMap(selections)
}

/// The window's own background, which the window draws and not the views in it.
private final class WindowBackground: NSView {
    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        bounds.fill()
    }
}

/// Stands in for a selection's material, in the system's flat colour for one in a list without the focus.
private final class SelectionColour: NSView {
    override func draw(_ dirtyRect: NSRect) {
        NSColor.unemphasizedSelectedContentBackgroundColor.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill()
    }
}

/// A window at the scale it is given. SwiftUI lays out and draws text and images at its window's scale, which is otherwise that
/// of the display.
private final class CaptureWindow: NSWindow {
    var scale: CGFloat = 2
    /// Whether it draws as the window in front does, though the tests' app is never the one in front. AppKit asks a window's
    /// `hasKeyAppearance`, which it doesn't declare, before it draws a selected row on the accent colour.
    var inFront = false

    override var isKeyWindow: Bool { inFront }
    @objc(hasKeyAppearance) var drawsAsKey: Bool { inFront }
    override var backingScaleFactor: CGFloat { scale }
}
