import AppKit
import SwiftUI
import Testing
import WebKit

/// Draws `view` as it shows in a window, in the light or the dark appearance, and attaches it to the test as
/// `<name>.png`. `scripts/test-mac` also puts it in `ios/build/mac-captures`. The view draws itself into the image, in a
/// window that is never on screen, so this needs no screen recording permission and shows nothing of anyone's desktop.
///
/// The image is always sRGB with two pixels to a point, whatever display the Mac has, so captures can be compared.
///
/// `inFront` draws it as in the window in front. `prepare` gets the view laid out, before it is drawn.
///
/// Put only fixture mail in a view given to this: captures go in pull requests, and the repo is public.
@MainActor
@discardableResult
func capture(
    _ view: some View, named name: String, size: CGSize, appearance: NSAppearance.Name = .aqua, inFront: Bool = false,
    prepare: (NSView) throws -> Void = { _ in }
) throws -> NSBitmapImageRep {
    let image = try draw(view, size: size, appearance: appearance, inFront: inFront, prepare: prepare)
    try keep(image, named: name)
    return image
}

/// `capture` for a view that works as it shows, such as a window that syncs: drawn once `isReady`.
@MainActor
func capture(
    _ view: some View, named name: String, size: CGSize, appearance: NSAppearance.Name, when isReady: () -> Bool
) async throws {
    let window = makeWindow(view, size: size, appearance: appearance)
    defer { window.close() }
    try await eventually(isReady)
    try keep(image(of: window), named: name)
}

/// `capture` of the window in front with mails in it: drawn once `isReady` takes what is laid out, `mails` web views have loaded
/// and the conversation has had one height for 200 ms, since a lazy stack lays its messages out a turn or so after the one
/// above. WebKit draws a page in a process of its own, so the page's own snapshot goes over each.
@MainActor
func captureWithMails(
    _ view: some View, named name: String, size: CGSize, appearance: NSAppearance.Name, mails: Int, when isReady: (NSView) -> Bool
) async throws {
    let window = makeWindow(view, size: size, appearance: appearance, inFront: true)
    defer { window.close() }
    let content = try #require(window.contentView)
    func heights(in view: NSView) -> [CGFloat] {
        [(view as? NSScrollView)?.documentView?.frame.height].compactMap(\.self) + view.subviews.flatMap(heights)
    }
    var (last, unchangedSince) = ([CGFloat](), ContinuousClock.now)
    try await eventually {
        let shown = mailWebViews(in: content), now = heights(in: content)
        let isLoaded = isReady(content) && shown.count == mails && shown.allSatisfy { !$0.isLoading && $0.bounds.height > 28 }
        if !isLoaded || now != last { (last, unchangedSince) = (now, .now) }
        return ContinuousClock.now - unchangedSince > .milliseconds(200)
    }
    for mail in mailWebViews(in: content) {
        let page = NSImageView(image: try await mail.takeSnapshot(configuration: nil))
        page.frame = mail.bounds
        mail.addSubview(page)
    }
    try keep(image(of: window), named: name)
}

/// The mails shown in `view`, from the top.
@MainActor
func mailWebViews(in view: NSView) -> [WKWebView] {
    func under(_ view: NSView) -> [WKWebView] { (view as? WKWebView).map { [$0] } ?? view.subviews.flatMap(under) }
    return under(view).sorted { $0.convert($0.bounds, to: nil).maxY > $1.convert($1.bounds, to: nil).maxY }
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
    inFront: Bool = false, prepare: (NSView) throws -> Void = { _ in }
) throws -> NSBitmapImageRep {
    let window = makeWindow(view, size: size, appearance: appearance, windowSpace: windowSpace, scale: scale, inFront: inFront)
    defer { window.close() }
    return try image(of: window, prepare: prepare)
}

@MainActor
private func makeWindow(
    _ view: some View, size: CGSize, appearance: NSAppearance.Name, windowSpace: NSColorSpace? = nil, scale: CGFloat = 2,
    inFront: Bool = false
) -> CaptureWindow {
    let host = NSHostingView(rootView: view)
    host.frame = CGRect(origin: .zero, size: size)
    let window = CaptureWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    window.scale = scale
    window.inFront = inFront
    window.isReleasedWhenClosed = false
    window.appearance = NSAppearance(named: appearance)
    if let windowSpace { window.colorSpace = windowSpace }
    let background = WindowBackground(frame: host.frame)
    background.addSubview(host)
    window.contentView = background
    host.layoutSubtreeIfNeeded()
    return window
}

@MainActor
private func image(of window: CaptureWindow, prepare: (NSView) throws -> Void = { _ in }) throws -> NSBitmapImageRep {
    let background = try #require(window.contentView)
    let host = try #require(background.subviews.first)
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
