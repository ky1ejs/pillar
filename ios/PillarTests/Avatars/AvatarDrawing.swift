import GRDB
import PillarAvatars
import PillarStore
import SwiftUI
import Testing
import UIKit

// How the app's tests look at an avatar: from outside, as `PillarAvatars` gives it to the app.

extension Pixels {
    init(_ image: UIImage) throws { self = try Pixels(#require(image.cgImage), scale: image.scale) }

    var image: UIImage { UIImage(cgImage: source, scale: scale, orientation: .up) }
}

/// A sender's initials, as their avatar draws them when it has no picture to show.
@MainActor
struct DrawnInitials {
    /// The circle's colour, read near its top edge, where no letter reaches.
    let color: Color

    init(sender: EmailAddress) {
        let renderer = ImageRenderer(content: AvatarView(sender: sender).frame(width: 40, height: 40))
        var pixel = [UInt8](repeating: 0, count: 4)
        if let circle = renderer.cgImage, let context = CGContext(
            data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
            context.draw(circle, in: CGRect(x: -20, y: -36, width: 40, height: 40))
        }
        #expect(pixel[3] == 255, "No circle for \(sender.address)")
        color = Color(.sRGB, red: Double(pixel[0]) / 255, green: Double(pixel[1]) / 255, blue: Double(pixel[2]) / 255)
    }
}

/// Shows the avatar of `sender` in a window of its own for `settling`, then until `accept` takes the drawing or 30
/// seconds pass, and returns the last one. What it looked up is then in memory, where `ImageRenderer`, which runs no
/// task, draws it from.
@MainActor
@discardableResult
func avatarOnScreen(
    _ sender: EmailAddress, verdict: DMARCVerdict = .pass, photos: ContactPhotos? = nil, icons: DomainIcons? = nil,
    settling: Duration = .zero, until accept: (Pixels) -> Bool = { _ in true }
) async throws -> Pixels {
    let host = try ImageHost()
    defer { host.close() }
    host.window.rootViewController = UIHostingController(
        rootView: AvatarView(sender: sender, verdict: verdict).environment(\.contactPhotos, photos)
            .environment(\.domainIcons, icons))
    let format = UIGraphicsImageRendererFormat()
    (format.scale, format.preferredRange) = (1, .standard)
    func draw() throws -> Pixels {
        host.window.layoutIfNeeded()
        return try Pixels(UIGraphicsImageRenderer(bounds: host.window.bounds, format: format).image { _ in
            host.window.drawHierarchy(in: host.window.bounds, afterScreenUpdates: true)
        })
    }
    _ = try draw()
    try await Task.sleep(for: settling)
    // Until a deadline, not for a count of tries, which a loaded 3-core runner can end before the icon walk does.
    let deadline = ContinuousClock.now + .seconds(30)
    while ContinuousClock.now < deadline {
        let pixels = try draw()
        if accept(pixels) { return pixels }
        try await Task.sleep(for: .milliseconds(20))
    }
    return try draw()
}

/// Whether `icons` has nothing under way or waiting: no walk of opened mail, no lookup for the inbox, no read of the
/// inbox and no request. A lookup that ended has stored its answer by then, and told the avatars on screen of any
/// picture it found. Read from the outside, since `DomainIcons` reports none of it; a name that is no longer there
/// reads as busy, so the wait fails rather than passing early.
@MainActor
func isIdle(_ icons: DomainIcons) -> Bool {
    let mirror = Mirror(reflecting: icons)
    let lists = ["walks", "waiting", "inboxWaiting", "inboxLookups", "requests", "pageRequests", "logoRequests"]
    guard lists.allSatisfy({ (mirror.descendant($0) as? any Collection)?.isEmpty == true }),
          let read = mirror.descendant("inboxRead") else { return false }
    return (read as? Task<Void, Never>) == nil
}

/// Waits until `icons` is idle, for at most 30 seconds: the signal that what was asked has been answered, which a check
/// that nothing more is asked or shown waits on (decision 0176).
@MainActor
func waitUntilIdle(_ icons: DomainIcons) async throws {
    let deadline = ContinuousClock.now + .seconds(30)
    while !isIdle(icons), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    #expect(isIdle(icons), "The icons' lookups never ended")
}

extension MailStore {
    /// How many logos and icons the walks have found. Each file is on disk before the store says so.
    func picturesFound() throws -> Int {
        try reader.read { db in
            try Int.fetchOne(db, sql: """
                SELECT (SELECT count(*) FROM openedDomain WHERE iconResult = 'icon')
                    + (SELECT count(*) FROM companyLogo WHERE hasLogo)
                """) ?? 0
        }
    }
}
