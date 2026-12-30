import CoreGraphics
import Foundation
import GRDB
@testable import PillarStore
import PillarSync
import SwiftUI
import Testing
@testable import PillarAvatars

/// Decision 0179: a company's picture that is a tile of one colour fills its circle, and every other shows as it is. All
/// pictures are made up, each 120 pixels a side unless it says otherwise.
@Suite(.timeLimit(.minutes(10)))
struct TilePictureTests {
    private nonisolated static let teal = CGColor(srgbRed: 0, green: 0.4, blue: 0.4, alpha: 1)
    private nonisolated static let orange = CGColor(srgbRed: 1, green: 0.6, blue: 0, alpha: 1)
    private nonisolated static let white = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
    private nonisolated static let black = CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
    private nonisolated static let tileColor = Color(.sRGB, red: 0, green: 0.4, blue: 0.4)

    private nonisolated static func picture(_ width: Int = 120, _ height: Int = 120, _ draw: (CGContext) -> Void) -> Data {
        TestImage.png(width, height, draw: draw)
    }

    private nonisolated static func fill(_ context: CGContext, _ color: CGColor, _ boxes: CGRect...) {
        context.setFillColor(color)
        context.fill(boxes)
    }

    private nonisolated static func box(_ x: Double, _ y: Double, _ width: Double, _ height: Double) -> CGRect {
        CGRect(x: x, y: y, width: width, height: height)
    }

    /// A tile inset by `inset` pixels with corners of `radius`, and a white letter on it.
    private nonisolated static func tile(
        in context: CGContext, side: Double = 120, inset: Double = 12.5, radius: Double = 9, letter: CGColor = white
    ) {
        let edge = box(inset, inset, side - 2 * inset, side - 2 * inset)
        context.setFillColor(teal)
        context.addPath(CGPath(roundedRect: edge, cornerWidth: radius, cornerHeight: radius, transform: nil))
        context.fillPath()
        fill(context, letter, box(side * 0.35, side * 0.3, side * 0.1, side * 0.4), box(side * 0.35, side * 0.3, side * 0.3, side * 0.1))
    }

    // MARK: Which pictures

    private nonisolated static let tiles: [String: Data] = [
        "rounded, on clear, with a mark outside": picture {
            tile(in: $0)
            fill($0, black, box(110, 14, 8, 2), box(113, 16, 2, 7))
        },
        "with a mark in its own colour": picture {
            tile(in: $0)
            fill($0, teal, box(111, 14, 7, 7))
        },
        "on white": picture {
            fill($0, white, box(0, 0, 120, 120))
            tile(in: $0)
        },
        "square": picture { tile(in: $0, inset: 6, radius: 0) },
        "very round corners": picture { tile(in: $0, radius: 25) },
        "far from the edge": picture { tile(in: $0, inset: 28) },
        "a clear letter": picture {
            tile(in: $0)
            $0.clear(box(50, 30, 12, 50))
        },
        "a dark letter": picture { tile(in: $0, letter: black) },
        "a disc": picture {
            tile(in: $0, letter: teal)
            $0.setFillColor(white)
            $0.fillEllipse(in: box(35, 35, 50, 50))
        },
        "as small as it may be": picture(96, 96) { tile(in: $0, side: 96, inset: 9.5, radius: 7) },
        "large": picture(900, 900) { tile(in: $0, side: 900, inset: 90, radius: 70) },
        "a pixel wider than high": picture(120, 119) { tile(in: $0, side: 119) },
    ]

    /// A teal shape through `points`.
    private nonisolated static func shape(in context: CGContext, _ points: [(Double, Double)]) {
        context.setFillColor(teal)
        context.addLines(between: points.map { CGPoint(x: $0.0, y: $0.1) })
        context.fillPath()
    }

    /// A page with a folded corner.
    private nonisolated static let page = [(12.0, 12.0), (108, 12), (108, 84), (84, 108), (12, 108)]
    private nonisolated static let pale = CGColor(srgbRed: 0.5, green: 0.7, blue: 0.7, alpha: 1)

    private nonisolated static let others: [String: Data] = [
        "a page with a folded corner": picture { shape(in: $0, page) },
        "a page with a folded corner and lines on it": picture {
            shape(in: $0, page)
            fill($0, white, box(30, 40, 60, 6), box(30, 55, 40, 6), box(30, 40, 6, 20))
        },
        "a page with a pale fold": picture {
            tile(in: $0, inset: 12, radius: 0)
            $0.clear(box(84, 84, 24, 24))
            fill($0, pale, box(84, 84, 12, 12))
        },
        "a notch at one corner": picture {
            tile(in: $0, inset: 12, radius: 0)
            $0.clear(box(83, 83, 25, 25))
        },
        "one round corner": picture {
            tile(in: $0, inset: 12, radius: 24)
            fill($0, teal, box(12, 12, 48, 96), box(12, 12, 96, 48))
        },
        "corners cut inwards": picture {
            tile(in: $0, inset: 12, radius: 0)
            $0.setFillColor(white)
            for (x, y) in [(2.0, 2.0), (2, 98), (98, 2), (98, 98)] { $0.fillEllipse(in: box(x, y, 20, 20)) }
        },
        "a plain tile": picture { fill($0, teal, box(12, 12, 96, 96)) },
        "a plain square with a name under it": picture {
            fill($0, teal, box(25, 40, 70, 70))
            for x in stride(from: 30.0, to: 90, by: 8) { fill($0, black, box(x, 18, 4, 7)) }
        },
        "a tile with a name under it": picture {
            tile(in: $0, inset: 25)
            for x in stride(from: 30.0, to: 90, by: 8) { fill($0, black, box(x, 8, 4, 7)) }
        },
        "a letter close to its tile's colour": picture {
            tile(in: $0, letter: CGColor(srgbRed: 0.07, green: 0.47, blue: 0.47, alpha: 1))
        },
        "a mark that touches the tile": picture {
            tile(in: $0)
            fill($0, black, box(105, 20, 9, 9))
        },
        "a paler border": picture {
            fill($0, pale, box(10, 10, 100, 100))
            tile(in: $0, inset: 12, radius: 0)
        },
        "a darker border around grey": picture {
            fill($0, black, box(10, 10, 100, 100))
            fill($0, CGColor(srgbRed: 0.5, green: 0.5, blue: 0.5, alpha: 1), box(12, 12, 96, 96))
            fill($0, white, box(40, 36, 12, 48), box(40, 36, 36, 12))
        },
        "a gradient": picture {
            for row in 0..<96 {
                let level = 0.3 + Double(row) / 96 * 0.12
                fill($0, CGColor(srgbRed: 0, green: level, blue: level, alpha: 1), box(12, 12 + Double(row), 96, 1))
            }
            fill($0, white, box(40, 36, 12, 48), box(40, 36, 36, 12))
        },
        "a thick frame": picture {
            fill($0, teal, box(10, 10, 100, 100))
            fill($0, white, box(32, 32, 56, 56))
        },
        "a thick frame around a letter": picture {
            fill($0, teal, box(10, 10, 100, 100))
            fill($0, white, box(30, 30, 60, 60))
            fill($0, teal, box(45, 40, 10, 40), box(45, 40, 30, 10))
        },
        "a heavy letter with two holes": picture {
            fill($0, teal, box(10, 10, 100, 100))
            fill($0, white, box(40, 28, 40, 22), box(40, 70, 40, 22))
        },
        "fills its square": picture {
            fill($0, teal, box(0, 0, 120, 120))
            fill($0, white, box(40, 30, 12, 50))
        },
        "fills its square but for its corners": picture { tile(in: $0, inset: 0, radius: 25) },
        "touches one side": picture { fill($0, teal, box(0, 10, 100, 100)) },
        "a letter on white": picture {
            fill($0, white, box(0, 0, 120, 120))
            fill($0, black, box(40, 20, 14, 80), box(40, 20, 45, 14))
        },
        "a letter on clear": picture { fill($0, teal, box(40, 20, 14, 80), box(40, 20, 45, 14)) },
        "a letter that touches the sides": picture { fill($0, teal, box(0, 0, 40, 120), box(0, 0, 120, 30), box(0, 90, 120, 30)) },
        "a letter as large as a tile": picture { fill($0, teal, box(10, 10, 40, 100), box(10, 10, 100, 30), box(10, 80, 100, 30)) },
        "wide": picture(120, 60) { fill($0, teal, box(0, 0, 120, 60)) },
        "wide, with a wide tile": picture(120, 80) { fill($0, teal, box(8, 8, 104, 64)) },
        "round": picture {
            $0.setFillColor(teal)
            $0.fillEllipse(in: box(10, 10, 100, 100))
        },
        "a ring": picture {
            $0.setStrokeColor(teal)
            $0.strokeEllipse(in: box(20, 20, 80, 80), width: 20)
        },
        "a frame": picture {
            fill($0, teal, box(10, 10, 100, 100))
            fill($0, white, box(24, 24, 72, 72))
        },
        "a thin border around white": picture {
            fill($0, teal, box(4, 4, 112, 112))
            fill($0, white, box(6, 6, 108, 108))
        },
        "a tile with a border of another colour": picture {
            fill($0, orange, box(8, 8, 104, 104))
            fill($0, teal, box(12, 12, 96, 96))
        },
        "a flag in stripes": picture {
            fill($0, teal, box(10, 10, 34, 100))
            fill($0, white, box(44, 10, 32, 100))
            fill($0, orange, box(76, 10, 34, 100))
        },
        "a flag with a cross": picture {
            fill($0, teal, box(10, 10, 100, 100))
            fill($0, white, box(40, 10, 14, 100), box(10, 53, 100, 14))
        },
        "a flag with another corner": picture {
            fill($0, teal, box(10, 10, 100, 100))
            fill($0, orange, box(10, 60, 50, 50))
        },
        "four squares": picture {
            fill($0, teal, box(10, 10, 48, 48))
            fill($0, orange, box(62, 10, 48, 48), box(10, 62, 48, 48))
            fill($0, black, box(62, 62, 48, 48))
        },
        "a letter cut out to the tile's edge": picture {
            fill($0, teal, box(10, 10, 100, 100))
            fill($0, white, box(50, 10, 20, 70))
        },
        "two colours": picture {
            fill($0, teal, box(10, 10, 100, 55))
            fill($0, orange, box(10, 65, 100, 45))
        },
        "a pale tile": picture { fill($0, CGColor(srgbRed: 0.93, green: 0.94, blue: 0.96, alpha: 1), box(10, 10, 100, 100)) },
        "a small calendar with two tabs": picture(32, 32) {
            tile(in: $0, side: 32, inset: 3, radius: 2)
            fill($0, teal, box(9, 29, 3, 1), box(20, 29, 3, 1))
        },
        "a small tile with a thin border": picture(32, 32) {
            fill($0, CGColor(srgbRed: 0.75, green: 0.75, blue: 0.75, alpha: 1), box(2, 2, 28, 28))
            tile(in: $0, side: 32, inset: 4, radius: 0)
        },
        "a small square": picture { fill($0, teal, box(40, 40, 40, 40)) },
        "a tile with much beside it": picture {
            tile(in: $0, inset: 25)
            fill($0, black, box(5, 5, 110, 10))
        },
        "clear all over": picture { _ in },
        "white all over": picture { fill($0, white, box(0, 0, 120, 120)) },
        "one pixel": picture(1, 1) { fill($0, teal, box(0, 0, 1, 1)) },
        "one row": picture(120, 1) { fill($0, teal, box(0, 0, 120, 1)) },
    ]

    /// The corner of a tile's picture is its colour, and so is all along its edges.
    @Test(arguments: tiles.keys.sorted())
    func aTileIsFilledToItsEdges(name: String) throws {
        let picture = try #require(Self.tiles[name].flatMap(TestImage.read))
        let filled = TilePicture.filled(picture)
        #expect(filled !== picture, "Not taken for a tile")
        // Never more pixels than the app keeps, so the work has a limit whatever comes.
        #expect(filled.width == min(120, max(picture.width, picture.height)) && filled.height == filled.width)
        let pixels = try Pixels(filled, scale: 1), side = Double(filled.width), rim = (side * 0.2).rounded()
        #expect(pixels.count(Self.tileColor) > Int(side * side * 0.7))
        for edge in [Self.box(0, 0, side, rim), Self.box(0, side - rim, side, rim), Self.box(0, 0, rim, side), Self.box(side - rim, 0, rim, side)] {
            let strip = try Pixels(try #require(filled.cropping(to: edge)), scale: 1)
            #expect(strip.count(Self.tileColor) == strip.source.width * strip.source.height, "Something else is at \(edge)")
        }
    }

    @Test(arguments: others.keys.sorted())
    func anyOtherPictureStaysAsItIs(name: String) throws {
        let picture = try #require(Self.others[name].flatMap(TestImage.read))
        #expect(TilePicture.filled(picture) === picture, "Taken for a tile")
    }

    /// A JPEG of a tile on white has noise around the edges of what it shows.
    @Test func aJPEGOfATileIsFilledToo() throws {
        let png = try #require(Self.tiles["on white"].flatMap(TestImage.read))
        let file = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(file, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, png, [kCGImageDestinationLossyCompressionQuality: 0.7] as CFDictionary)
        try #require(CGImageDestinationFinalize(destination))
        let jpeg = try #require(TestImage.read(file as Data)), filled = TilePicture.filled(jpeg)
        try #require(filled !== jpeg)
        let corner = try Pixels(try #require(filled.cropping(to: Self.box(0, 0, 20, 20))), scale: 1)
        #expect(corner.count(Self.tileColor) == 400)
    }

    /// The pictures with the most to join and to count: every pixel of its own colour, and every other one the same.
    @Test func aPictureOfNothingButNoiseEnds() throws {
        let noise = Self.picture { context in
            for y in 0..<120 {
                for x in 0..<120 {
                    let color = CGColor(srgbRed: Double(x) / 130, green: Double(y) / 130, blue: Double(x ^ y) / 130, alpha: 1)
                    Self.fill(context, color, Self.box(Double(x), Double(y), 1, 1))
                }
            }
        }
        let checks = Self.picture { context in
            for y in 0..<120 { for x in 0..<120 where (x + y).isMultiple(of: 2) { Self.fill(context, Self.teal, Self.box(Double(x), Double(y), 1, 1)) } }
        }
        for data in [noise, checks] {
            let picture = try #require(TestImage.read(data))
            #expect(TilePicture.filled(picture) === picture)
        }
    }

    /// Something that hardly differs from the tile's colour, beside a letter that does, is still there on the filled one.
    @Test func whatIsFaintOnATileStays() throws {
        let faint = Color(.sRGB, red: 0, green: 0.45, blue: 0.45)
        let picture = try #require(TestImage.read(Self.picture {
            Self.tile(in: $0)
            Self.fill($0, CGColor(srgbRed: 0, green: 0.45, blue: 0.45, alpha: 1), Self.box(84, 40, 10, 40))
        }))
        let filled = TilePicture.filled(picture)
        try #require(filled !== picture)
        #expect(try Pixels(filled, scale: 1).count(faint) == Pixels(picture, scale: 1).count(faint))
    }

    // MARK: Logos with a gradient or a stroke (decision 0185)

    /// An inset tile with round corners, `fill` its colour, and a white letter on it, or `drawing` in its place.
    private nonisolated static func logo(
        _ gradient: String, fill: String = "url(#a)", drawing: String = "<path fill='#fff' d='M35 30h10v15h10v-15h10v40h-10v-15h-10v15h-10z'/>"
    ) -> Data {
        TestLogo.file("""
            <defs>\(gradient)</defs>
            <path fill="\(fill)" d="M18 10h64a8 8 0 0 1 8 8v64a8 8 0 0 1-8 8h-64a8 8 0 0 1-8-8v-64a8 8 0 0 1 8-8z"/>\(drawing)
            """)
    }

    private nonisolated static func linear(_ stops: String, _ attributes: String = "") -> String {
        "<linearGradient id='a' \(attributes)>\(stops)</linearGradient>"
    }

    private nonisolated static func radial(_ stops: String, _ attributes: String = "") -> String {
        "<radialGradient id='a' \(attributes)>\(stops)</radialGradient>"
    }

    /// Whether each is a tile of one colour to its edge.
    private nonisolated static let logos: [String: (file: Data, isTile: Bool)] = [
        "no gradient": (logo("", fill: "#006666"), true),
        "a gradient of one colour": (logo(linear("<stop stop-color='#066'/><stop offset='1' stop-color='#066'/>")), true),
        "a gradient in the letter": (logo(
            linear("<stop stop-color='#f90'/><stop offset='1' stop-color='#fff'/>"), fill: "#006666",
            drawing: "<path fill='url(#a)' d='M35 30h10v15h10v-15h10v40h-10v-15h-10v15h-10z'/>"), true),
        "a glow behind the letter": (logo(radial(
            "<stop stop-color='#3aa'/><stop offset='1' stop-color='#066'/>", "r='.3'")), true),
        "a stroked square on it": (logo("", fill: "#006666", drawing: """
            <rect x="35" y="35" width="30" height="30" fill="#f90" stroke="#fff" stroke-width="4"/><circle cx="50" cy="28" r="4" fill="#fff"/>
            <path fill="#fff" d="M30 72l20-12l20 12z"/>
            """), true),
        "from one colour to another": (logo(linear("<stop stop-color='#066'/><stop offset='1' stop-color='#609'/>")), false),
        "down": (logo(linear("<stop stop-color='#066'/><stop offset='1' stop-color='#0aa'/>", "x2='0' y2='1'")), false),
        "a little darker below": (logo(linear("<stop stop-color='#077'/><stop offset='1' stop-color='#055'/>", "x2='0' y2='1'")), false),
        "one colour, and another at one side": (logo(linear(
            "<stop offset='.8' stop-color='#066'/><stop offset='1' stop-color='#0aa'/>")), false),
        "two halves": (logo(linear("<stop offset='.5' stop-color='#066'/><stop offset='.5' stop-color='#088'/>")), false),
        "stripes": (logo(linear(
            "<stop offset='.5' stop-color='#066'/><stop offset='.5' stop-color='#0aa'/>", "x2='.1' spreadMethod='repeat'")), false),
        "fading to white": (logo(linear("<stop stop-color='#066'/><stop offset='1' stop-color='#fff'/>")), false),
        "fading to clear": (logo(linear("<stop stop-color='#066'/><stop offset='1' stop-color='#066' stop-opacity='0'/>")), false),
        "darker towards the edge": (logo(radial("<stop offset='.5' stop-color='#088'/><stop offset='1' stop-color='#044'/>")), false),
        "a glow at one corner": (logo(radial(
            "<stop stop-color='#0dd'/><stop offset='1' stop-color='#066'/>", "cx='0' cy='0' r='.6'")), false),
        "a border drawn as a stroke": (TestLogo.file("""
            <rect x="12" y="12" width="76" height="76" fill="#066" stroke="#f90" stroke-width="4"/>
            <path fill="#fff" d="M35 30h10v15h10v-15h10v40h-10v-15h-10v15h-10z"/>
            """), false),
    ]

    /// The app reads each of these files. One that has a gradient to its edge stays as it is, and one that has it only inside
    /// is filled around it, with all that is drawn on it kept.
    @Test(arguments: logos.keys.sorted())
    func aLogoIsATileOnlyIfItsEdgeHasOneColour(name: String) throws {
        let (file, isTile) = try #require(Self.logos[name])
        let picture = try #require(CompanyLogoFile(file, timeLimit: .seconds(600))?.image(), "It is refused")
        let filled = TilePicture.filled(picture)
        guard isTile else {
            #expect(filled === picture, "Taken for a tile")
            return
        }
        try #require(filled !== picture, "Not taken for a tile")
        let all = try Pixels(filled, scale: 1)
        #expect(all.bounds(Self.tileColor) == Self.box(0, 0, 120, 120))
        // What is within the tile's edge is as it was, pixel for pixel.
        func inside(_ image: CGImage) throws -> Data {
            let part = try #require(image.cropping(to: Self.box(16, 16, 88, 88)))
            let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
            let context = try #require(CGContext(
                data: nil, width: 88, height: 88, bitsPerComponent: 8, bytesPerRow: 352, space: space,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            context.draw(part, in: Self.box(0, 0, 88, 88))
            return Data(bytes: try #require(context.data), count: 88 * 352)
        }
        #expect(try inside(filled) == inside(picture))
    }

    // MARK: In the circle

    /// Icons as an earlier version kept them, for `shop.example`, read by the app's own code with no site to ask.
    @MainActor
    private struct Kept {
        let icons: DomainIcons
        private let folder = FileManager.default.temporaryDirectory.appending(path: "TilePictureTests-\(UUID().uuidString)")

        init(_ picture: Data, isLogo: Bool) async throws {
            let store = try MailStore.inMemory()
            try await #require(store.reader as? DatabaseQueue).write { db in
                try db.execute(sql: isLogo
                    ? "INSERT INTO companyLogo (domain, askedAt, hasLogo) VALUES ('shop.example', 0, 1)"
                    : "INSERT INTO iconHost (host, askedAt, result) VALUES ('shop.example', 0, 'icon')")
            }
            let sites = RecordingSites { _ in
                Issue.record("A site was asked")
                return .missing
            }
            icons = DomainIcons(
                store: store, fetcher: DomainIconFetcher(transport: sites, trackers: TrackerHosts([])), folder: folder,
                isOnline: { true })
            let file = try #require(URL(string: "https://shop.example" + (isLogo ? "/logo" : "")))
            try await icons.cache.store(picture, mimeType: "image/png", at: file, generation: icons.cache.generation)
        }

        func remove() { try? FileManager.default.removeItem(at: folder) }

        /// The avatar in the middle of a purple square, 3 pixels a point.
        func draw(isRecipient: Bool, in scheme: ColorScheme) throws -> Pixels {
            let sender = EmailAddress(address: "hello@news.shop.example")
            let renderer = ImageRenderer(
                content: AvatarView(sender: sender, verdict: isRecipient ? .unknown : .pass, isRecipient: isRecipient)
                    .frame(width: 40, height: 40).background(Color(.sRGB, red: 0.5, green: 0, blue: 0.5))
                    .environment(\.domainIcons, icons).environment(\.colorScheme, scheme))
            renderer.scale = 3
            return try Pixels(try #require(renderer.cgImage), scale: 3)
        }
    }

    /// In a row and in compose, light and dark: the tile's colour reaches the circle's edge all around, and nothing in the
    /// circle but its letter has another. A picture that is no tile has the same white around it as before.
    @MainActor
    @Test(arguments: [true, false], [true, false])
    func aKeptTileFillsItsCircle(isLogo: Bool, isRecipient: Bool) async throws {
        let tile = try await Kept(try #require(Self.tiles["rounded, on clear, with a mark outside"]), isLogo: isLogo)
        defer { tile.remove() }
        let round = try await Kept(try #require(Self.others["round"]), isLogo: isLogo)
        defer { round.remove() }
        for kept in [tile, round] {
            let picture = isLogo ? await kept.icons.logo(for: "news.shop.example") : await kept.icons.icon(for: "news.shop.example")
            try #require(picture != nil)
        }
        var counts: [[Int]] = []
        for scheme in [ColorScheme.light, .dark] {
            let filled = try tile.draw(isRecipient: isRecipient, in: scheme)
            // Within the edge that the circle draws in grey.
            let circle = try #require(filled.bounds(Self.tileColor))
            #expect(circle.width > 38.5 && circle.height > 38.5, "The colour ends at \(circle)")
            #expect(filled.count(.black) == 0, "The mark shows")
            // The letter's strokes: 12 by 48 pixels, and the rest of 36 by 12.
            #expect(abs(filled.count(.white) - 864) <= 60, "\(filled.count(.white)) white pixels")

            let ringed = try round.draw(isRecipient: isRecipient, in: scheme)
            let disc = try #require(ringed.bounds(Self.tileColor))
            #expect(abs(disc.width - 100.0 / 3) <= 1, "\(disc)")
            #expect(ringed.count(.white) > 2_000, "\(ringed.count(.white)) white pixels")
            counts.append([filled, ringed].flatMap { [$0.count(Self.tileColor), $0.count(.white)] })
        }
        // A few pixels of the circle's smoothed edge change from one drawing to the next, in light mode alone too.
        let differences = zip(counts[0], counts[1]).map { abs($0 - $1) }
        #expect(differences.allSatisfy { $0 <= 40 }, "Dark mode draws them differently: \(counts)")
    }

    /// The rows of one company appear together, before any has its picture, from several of its domains. One read, one image.
    @MainActor
    @Test(arguments: [true, false])
    func rowsThatAppearTogetherShareTheWork(isLogo: Bool) async throws {
        let kept = try await Kept(try #require(Self.tiles["square"]), isLogo: isLogo)
        defer { kept.remove() }
        let rows = (0..<12).map { row in
            let domain = ["shop.example", "news.shop.example", "mail.shop.example"][row % 3]
            return Task { isLogo ? await kept.icons.logo(for: domain) : await kept.icons.icon(for: domain) }
        }
        var images: [CGImage?] = []
        for row in rows { images.append(await row.value) }
        let first = try #require(images[0])
        #expect(images.allSatisfy { $0 === first }, "Rows have copies of their own")
        #expect(await kept.icons.cache.fileReads.all == 1)
        #expect(TilePicture.runsOnMain.withLock { $0 } == 0)
    }

    /// One look for each file, off the main thread, however many senders and rows show it: they all get the same image.
    @MainActor
    @Test(arguments: [true, false])
    func aPictureIsLookedAtOnceAndOffTheMainThread(isLogo: Bool) async throws {
        let picture = try #require(Self.tiles["square"]), kept = try await Kept(picture, isLogo: isLogo)
        defer { kept.remove() }
        func read(_ domain: String) async -> CGImage? {
            isLogo ? await kept.icons.logo(for: domain) : await kept.icons.icon(for: domain)
        }
        let first = try #require(await read("shop.example"))
        #expect(try Pixels(first, scale: 1).bounds(Self.tileColor) == Self.box(0, 0, 120, 120), "It isn't filled")
        for domain in ["shop.example", "news.shop.example", "shop.example", "mail.shop.example"] {
            #expect(await read(domain) === first, "\(domain)")
            #expect((isLogo ? kept.icons.logoInMemory(for: domain) : kept.icons.iconInMemory(for: domain)) === first, "\(domain)")
        }
        #expect(await kept.icons.cache.fileReads.all == 1)
        #expect(TilePicture.runsOnMain.withLock { $0 } == 0)
    }
}

private extension CGContext {
    func strokeEllipse(in box: CGRect, width: Double) {
        setLineWidth(width)
        strokeEllipse(in: box)
    }
}
