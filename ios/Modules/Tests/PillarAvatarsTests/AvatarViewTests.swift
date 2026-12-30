import CoreGraphics
import ImageIO
import PillarStore
import SwiftUI
import Testing
import UniformTypeIdentifiers
@testable import PillarAvatars

/// The avatar by itself: which picture it shows and how large. The app's tests have it in its rows, on screen.
@MainActor
@Suite(.timeLimit(.minutes(10)))
struct AvatarViewTests {
    private static let ada = EmailAddress(name: "Ada Fernsby", address: "ada@example.com")

    /// Every combination of what there is to show: the photo, or else the logo, or else the icon, or else initials.
    @Test func aPhotoGoesBeforeAnIconAndAnIconBeforeInitials() throws {
        let photo = try image(), logo = try image(), icon = try image()
        #expect(photo != icon && logo != icon, "Two images are alike, so this can't tell")
        #expect(AvatarPicture(photo: photo, icon: icon) == .photo(photo))
        #expect(AvatarPicture(photo: photo, icon: nil) == .photo(photo))
        #expect(AvatarPicture(photo: nil, icon: icon) == .icon(icon))
        #expect(AvatarPicture(photo: nil, icon: nil) == .initials)
        #expect(AvatarPicture(photo: photo, logo: logo, icon: icon) == .photo(photo))
        #expect(AvatarPicture(photo: nil, logo: logo, icon: icon) == .logo(logo))
    }

    /// The UI tests find an avatar by these.
    @Test func theIdentifiersStay() {
        #expect(AvatarView.id == "sender-avatar")
        #expect(AvatarView.photoID == "sender-contact-photo")
        #expect(AvatarView.logoID == "sender-company-logo")
        #expect(AvatarView.iconID == "sender-domain-icon")
    }

    /// The circle is as tall as the lines beside it up to its full size, and the layout is always as tall as the lines.
    /// The heights are fixed, since the device's languages set those of text and a test can't: 33 to 40 pt are English
    /// from the smallest to the default text size, and 42 and 45 are small and medium with Thai in the language list.
    @Test(arguments: [33.0, 36, 38, 40, 42, 45, 144])
    func theCircleFitsLinesOfAnyHeight(lines: Double) throws {
        let renderer = ImageRenderer(content: AvatarBesideLines {
            Color.clear.frame(height: lines)
            AvatarView(sender: Self.ada)
        }.frame(width: 350))
        renderer.scale = 3
        let drawn = try Pixels(try #require(renderer.cgImage), scale: 3)
        let circle = try #require(drawn.bounds(InitialsAvatar(sender: Self.ada).color), "No avatar")
        let expected = min(AvatarView.size, lines), height = Double(drawn.source.height) / 3
        let values = "lines \(lines) pt, layout \(height), circle \(circle)"
        #expect(height == lines, "The layout isn't as tall as its lines: \(values)")
        #expect(abs(circle.width - expected) <= 1 && abs(circle.height - expected) <= 1, "The circle isn't \(expected) pt: \(values)")
    }

    /// Contacts can hold a photo lying on its side with a note of which way is up. A large one is kept no larger than the
    /// circle needs.
    @Test(arguments: [(CGImagePropertyOrientation.up, 180, 120), (.right, 120, 180), (.down, 180, 120)])
    func aPhotoIsKeptUprightAndSmall(orientation: CGImagePropertyOrientation, width: Int, height: Int) async throws {
        let picture = TestImage.png(900, 600) { context in
            context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 450, height: 600))
            context.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
            context.fill(CGRect(x: 450, y: 0, width: 450, height: 600))
        }
        let file = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(file, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(
            destination, try #require(TestImage.read(picture)),
            [kCGImagePropertyOrientation: orientation.rawValue] as CFDictionary)
        try #require(CGImageDestinationFinalize(destination))

        let contacts = HeldContacts(), photos = ContactPhotos(contacts: contacts)
        let lookup = Task { await photos.photo(for: "ada@example.com") }
        try await contacts.waitForReads(1)
        contacts.answer(file as Data)
        let photo = try #require(await lookup.value)
        #expect(photo.width == width && photo.height == height, "\(photo.width)x\(photo.height)")
        // The red half: left as it is, right when turned upside down, and on top when lying on its side.
        let red = try #require(try Pixels(photo, scale: 1).bounds(Color(hex: 0xFE0000)), "No red")
        switch orientation {
        case .up: #expect(red.maxX < 100, "\(red)")
        case .down: #expect(red.minX > 80, "\(red)")
        default: #expect(red.maxY < 100, "\(red)")
        }
    }

    // MARK: The fake-data mode

    /// Decision 0106: the fake sites serve files as a site does, which the app takes: icons, one of them a JPEG that only a
    /// home page names, and two logos. It refuses the third logo.
    @Test func theFakeSitesServeIconsAndLogosTheAppTakes() async throws {
        let fetcher = DomainIconFetcher(transport: FakeDomainIconTransport(arguments: []))
        for host in ["fernway.example", "gazette.example.com", "brackenbury.example"] {
            #expect(TestIcon.size(try await fetcher.icon(for: host)) == "120x120", "\(host)")
        }
        for host in ["elsewhere.example", "quillfeather.example"] {
            #expect(try await fetcher.icon(for: host) == nil, "\(host)")
        }
        let named = try await fetcher.iconNamedByHomePage(of: "quillfeather.example", hasAnswered: true)
        #expect(TestIcon.size(named?.data) == "120x120")
        let jpeg = try #require(FakeDomainIcons.files["images.quillfeather.example"])
        #expect(jpeg.starts(with: [0xFF, 0xD8, 0xFF]))

        let records = FakeCompanyLogos()
        for (domain, isTaken) in ["tidewell.example": true, "marrowby.example": true, "brackenbury.example": false] {
            let logo = try #require(await records.logoURL(for: domain))
            #expect(FakeCompanyLogos.files[logo.absoluteString] != nil, "\(domain)")
            #expect(TestIcon.size(try await fetcher.logo(at: logo)) == (isTaken ? "120x120" : nil), "\(domain)")
        }
        #expect(try await records.logoURL(for: "fernway.example") == nil)

        let arguments = ["--pillar-fake-icons=unreachable"]
        let unreachable = DomainIconFetcher(transport: FakeDomainIconTransport(arguments: arguments))
        await #expect(throws: DomainIconFetcher.NoAnswer.self) { try await unreachable.icon(for: "fernway.example") }
        await #expect(throws: URLError.self) { try await FakeCompanyLogos(arguments: arguments).logoURL(for: "tidewell.example") }
    }

    private func image() throws -> CGImage { try #require(TestImage.read(TestIcon.png(8, 8))) }
}
