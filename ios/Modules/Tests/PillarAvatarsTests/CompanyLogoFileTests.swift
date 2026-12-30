import AppKit
import CoreGraphics
import Foundation
import Synchronization
import Testing
@testable import PillarAvatars

/// What the logo reader takes, what it refuses, and what a hostile file can cost (decisions 0135, 0156, 0180 and 0185).
@Suite(.timeLimit(.minutes(10)))
struct CompanyLogoFileTests {
    private static let shape = "<rect width=\"100\" height=\"100\"/>"

    /// Longer than any file here takes, so that a slow machine ends no read.
    private static let ample = Duration.seconds(600)

    private static func read(_ file: Data) -> CompanyLogoFile? { CompanyLogoFile(file, timeLimit: ample) }

    private static func image(_ file: Data) -> CGImage? { read(file)?.image() }

    /// The colour at a point of the drawing, from its top left corner, as `rrggbb`.
    private static func color(_ image: CGImage, _ x: Int, _ y: Int) throws -> String {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = try #require(CGContext(
            data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: -x, y: y + 1 - image.height, width: image.width, height: image.height))
        return pixel.prefix(3).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Accepted

    /// Each construct, with points of the 120-pixel drawing it paints and points it leaves white. A unit is 1.2 pixels.
    private static let known: [(name: String, body: String, painted: [(Int, Int)], white: [(Int, Int)], color: String)] = [
        ("rect", "<rect x='10' y='20' width='50' height='30' fill='#c00'/>", [(15, 27), (70, 57)], [(15, 20), (75, 57), (15, 63)], "cc0000"),
        ("rect in px", "<rect x='10px' width='50px' height='50px' fill='#c00'/>", [(15, 5)], [(8, 5)], "cc0000"),
        ("polygon", "<polygon points='0,0 100,0 0,100' fill='#CC0000'/>", [(5, 5), (50, 50)], [(100, 100)], "cc0000"),
        ("polygon without commas", "<polygon points=' 0 0 100 0 0 100 '/>", [(5, 5)], [(100, 100)], "000000"),
        ("M L H V Z", "<path d='M10 10L90 10V90H10Z'/>", [(60, 60), (14, 14)], [(5, 60), (115, 60)], "000000"),
        ("m l h v z", "<path d='m10 10l80 0v80h-80z'/>", [(60, 60), (14, 14)], [(5, 60), (115, 60)], "000000"),
        ("moves with more points", "<path d='M10 10 90 10 90 90zm0 0 0 80 80 0'/>", [(100, 60), (20, 80)], [(5, 60)], "000000"),
        ("a line after a close", "<path d='M50 50h40v40zh-40v-40z'/>", [(100, 80), (20, 45)], [(100, 20), (20, 100)], "000000"),
        ("C", "<path d='M0 50C0 0 100 0 100 50'/>", [(60, 30)], [(60, 10), (60, 70)], "000000"),
        ("c", "<path d='M0 50c0-50 100-50 100 0'/>", [(60, 30)], [(60, 10), (60, 70)], "000000"),
        ("Q", "<path d='M0 50Q50-50 100 50'/>", [(60, 10)], [(2, 10), (60, 70)], "000000"),
        ("q", "<path d='M0 50q50-100 100 0'/>", [(60, 10)], [(2, 10), (60, 70)], "000000"),
        ("numbers run together", "<path d='M1e1.0L90-.0.9e2.9e2'/>", [(100, 50)], [(20, 100)], "000000"),
        ("black", "<g fill='#fff'><rect width='50' height='50' fill='black'/></g>", [(20, 20)], [(90, 90)], "000000"),
        ("white", "<rect width='100' height='100'/><rect width='50' height='50' fill='white'/>", [(90, 90)], [(20, 20)], "000000"),
        ("fill from the group", "<g fill='#0000ff'><g><rect width='50' height='50'/></g></g>", [(20, 20)], [(90, 90)], "0000ff"),
        ("none", "<rect width='50' height='50'/><rect width='100' height='100' fill='none'/>", [(20, 20)], [(90, 90)], "000000"),
        ("nonzero", "<path fill-rule='nonzero' d='M0 0h100v100h-100zM25 25h50v50h-50z'/>", [(5, 5), (60, 60)], [], "000000"),
        ("evenodd", "<path fill-rule='evenodd' d='M0 0h100v100h-100zM25 25h50v50h-50z'/>", [(5, 5)], [(60, 60)], "000000"),
        ("defs draw nothing", "<defs><rect width='100' height='100'/></defs><rect width='50' height='50'/>", [(20, 20)], [(90, 90)], "000000"),
        ("S", "<path d='M0 50C0 0 50 0 50 50S100 100 100 50'/>", [(30, 36), (90, 80)], [(90, 45), (30, 80)], "000000"),
        ("s", "<path d='m0 50c0-50 50-50 50 0s50 50 50 0'/>", [(30, 36), (90, 80)], [(90, 45), (30, 80)], "000000"),
        ("S after no curve", "<path d='M0 50L50 50S50 0 100 50'/>", [(70, 54)], [(30, 40), (70, 66)], "000000"),
        ("S after Q", "<path d='M0 50Q25 0 50 50S50 0 100 50'/>", [(30, 45), (70, 54)], [(30, 75), (70, 66)], "000000"),
        ("T", "<path d='M0 50Q25 0 50 50T100 50'/>", [(30, 45), (90, 75)], [(90, 45), (30, 75)], "000000"),
        ("t", "<path d='m0 50q25-50 50 0t50 0'/>", [(30, 45), (90, 75)], [(90, 45), (30, 75)], "000000"),
        ("T again", "<path d='M0 50Q12.5 0 25 50T50 50 75 50 100 50'/>", [(15, 45), (45, 75), (75, 45), (105, 75)],
         [(15, 75), (45, 45), (75, 75), (105, 45)], "000000"),
        ("T after no curve", "<path d='M0 0L50 0T100 100L0 100z'/>", [(60, 60)], [(110, 10)], "000000"),
        ("A", "<path d='M10 50A40 40 0 0 1 90 50'/>", [(60, 30)], [(60, 80), (20, 20)], "000000"),
        ("a, its flags run together", "<path d='M10 50a40 40 0 0080 0'/>", [(60, 80)], [(60, 30), (20, 100)], "000000"),
        ("A, the long way", "<path d='M50 30A20 20 0 1 1 30 50'/>", [(70, 70), (80, 60)], [(36, 36)], "000000"),
        ("A, turned", "<path d='M20 20A42.43 10 45 0 1 80 80'/>", [(64, 56)], [(56, 64), (72, 48)], "000000"),
        ("circle", "<circle cx='50' cy='50px' r='30' fill='#c00'/>", [(60, 60), (60, 30), (90, 60)], [(30, 30), (60, 100)], "cc0000"),
        ("circle at the corner", "<circle r='50'/>", [(20, 20)], [(60, 60)], "000000"),
        ("ellipse", "<ellipse cx='50' cy='50' rx='40' ry='10'/>", [(20, 60), (60, 60)], [(60, 40), (5, 60)], "000000"),
        ("circle and ellipse of nothing", "<circle/><circle cx='50' cy='50' r='0'/><ellipse/><ellipse rx='50' ry='0'/><rect width='9' height='9'/>",
         [(5, 5)], [(60, 60), (30, 0)], "000000"),
        ("translate by x", "<rect transform='translate(50)' width='50' height='50'/>", [(90, 20)], [(20, 20), (90, 90)], "000000"),
        ("translate", "<g transform='translate(50,50)'><rect width='50' height='50'/></g>", [(90, 90)], [(20, 20), (90, 20)], "000000"),
        ("scale", "<polygon transform='scale(2)' points='0,0 25,0 25,25 0,25'/>", [(50, 50)], [(70, 70)], "000000"),
        ("scale by two", "<rect transform='scale(2 .5)' width='50' height='50'/>", [(110, 20)], [(20, 40)], "000000"),
        ("scale mirrored", "<path transform='scale(-1 1)translate(-100)' d='M0 0h30v100h-30z'/>", [(110, 60)], [(10, 60)], "000000"),
        ("rotate", "<rect transform='rotate(90)' y='-50' width='50' height='50'/>", [(20, 20)], [(90, 20), (20, 90)], "000000"),
        ("rotate by more than a turn", "<rect transform='rotate(-990)' y='-50' width='50' height='50'/>", [(20, 20)], [(90, 20)], "000000"),
        ("rotate around a point", "<rect transform='rotate(90 50 50)' width='100' height='20'/>", [(110, 60)], [(60, 10), (60, 110)], "000000"),
        ("matrix", "<rect transform='matrix(0 1 -1 0 100 0)' width='100' height='20'/>", [(110, 60)], [(60, 10), (60, 110)], "000000"),
        ("the last transform first", "<rect transform=' translate( 50 , 0 ) , scale(.5) ' width='100' height='100'/>",
         [(90, 30)], [(20, 30), (110, 80)], "000000"),
        ("a transform in a transform", "<g transform='translate(50)'><circle transform='scale(.5)' cx='50' cy='50' r='50'/></g>",
         [(90, 30)], [(20, 30), (90, 80)], "000000"),
        ("a group's transform ends with it", "<g transform='translate(50)'/><rect transform='' width='50' height='50'/>",
         [(20, 20)], [(90, 20)], "000000"),
        ("opacity", "<rect width='50' height='50' fill='#f00' opacity='.5'/>", [(20, 20)], [(90, 90)], "ff8080"),
        ("fill-opacity", "<rect width='50' height='50' fill='#f00' fill-opacity=' 0.5 '/>", [(20, 20)], [(90, 90)], "ff8080"),
        ("both", "<rect width='50' height='50' fill='#f00' opacity='.5' fill-opacity='.4'/>", [(20, 20)], [(90, 90)], "ffcccc"),
        ("fill-opacity from the group", "<g fill-opacity='.5'><rect width='50' height='50' fill='#f00'/></g>", [(20, 20)], [(90, 90)], "ff8080"),
        ("fill-opacity in place of the group's", "<g fill-opacity='.1'><rect width='50' height='50' fill='#f00' fill-opacity='.5'/></g>",
         [(20, 20)], [(90, 90)], "ff8080"),
        ("opacity past 1", "<rect width='50' height='50' fill='#f00' opacity='7'/>", [(20, 20)], [(90, 90)], "ff0000"),
        ("opacity below 0", "<rect width='50' height='50' fill='#f00'/><g opacity='-1'><rect width='100' height='100'/></g>",
         [(20, 20)], [(90, 90)], "ff0000"),
        ("opacity too small to hold", "<rect width='50' height='50' fill='#f00'/><g opacity='1e-30'><rect width='100' height='100' opacity='1e-30'/></g>",
         [(20, 20)], [(90, 90)], "ff0000"),
        ("a group's opacity, on its overlapping shapes as one",
         "<g opacity='.5'><rect width='100' height='50'/><rect width='50' height='50' fill='#f00'/><rect x='50' width='50' height='50' fill='#f00'/></g>",
         [(20, 20), (90, 20)], [(90, 90)], "ff8080"),
        ("a group's opacity in another's", "<g opacity='.5'><g opacity='.4'><rect width='50' height='50'/><rect width='50' height='50' fill='#f00'/></g></g>",
         [(20, 20)], [(90, 90)], "ffcccc"),
        ("opacity ends with its group", "<g opacity='.5'><g/><defs><g opacity='.5'><rect/></g></defs></g><rect width='50' height='50' fill='#f00'/>",
         [(20, 20)], [(90, 90)], "ff0000"),
        ("rgb()", "<rect width='50' height='50' fill='rgb( 204 , 0,17)'/>", [(20, 20)], [(90, 90)], "cc0011"),
        ("text beside shapes", "<title>A &amp; B</title><desc>&#x41;</desc><!-- c --><rect id='caf\u{E9}' class='b' xml:space='preserve' width='50' height='50'><title>D</title></rect>",
         [(20, 20)], [(90, 90)], "000000"),
    ]

    @Test(arguments: known.indices)
    func aKnownConstructIsDrawn(index: Int) throws {
        let (name, body, painted, white, color) = Self.known[index]
        let image = try #require(Self.image(TestLogo.file(body)), "\(name) was refused")
        #expect(image.width == 120 && image.height == 120)
        for (x, y) in painted { #expect(try Self.color(image, x, y) == color, "\(name) at \(x), \(y)") }
        for (x, y) in white { #expect(try Self.color(image, x, y) == "ffffff", "\(name) at \(x), \(y)") }
    }

    @Test(arguments: [
        ("aqua", "00ffff"), ("black", "000000"), ("blue", "0000ff"), ("fuchsia", "ff00ff"), ("gray", "808080"), ("green", "008000"),
        ("lime", "00ff00"), ("maroon", "800000"), ("navy", "000080"), ("olive", "808000"), ("purple", "800080"), ("red", "ff0000"),
        ("silver", "c0c0c0"), ("teal", "008080"), ("yellow", "ffff00"),
    ])
    func aBasicColourIsKnownByName(name: String, color: String) throws {
        let image = try #require(Self.image(TestLogo.file("<rect width='100' height='100' fill='\(name)'/>")))
        #expect(try Self.color(image, 60, 60) == color)
    }

    /// `opacity` on the root fades the whole drawing.
    @Test func theRootsOpacityIsAGroups() throws {
        let body = "<rect width='100' height='100'/><rect width='100' height='100' fill='red'/>"
        let image = try #require(Self.image(TestLogo.file(body, root: "opacity='.5'")))
        #expect(try Self.color(image, 60, 60) == "ff8080")
    }

    /// What SVG says of an arc that can't be drawn as written: a radius of 0 makes it a line, radii too small for its
    /// ends grow until they reach, and one that ends where it began is nothing. A radius below 0 counts as above it.
    @Test func anArcOutOfRangeIsDrawnAsSVGSays() throws {
        func drawing(_ d: String) throws -> [UInt8] {
            let image = try #require(Self.image(TestLogo.file("<path d='\(d)'/>")), "\(d)")
            return try Self.pixels { $0.draw(image, in: CGRect(x: 0, y: 0, width: 120, height: 120)) }
        }
        let line = try drawing("M0 0L100 100L0 100z")
        for radii in ["0 9", "9 0", "0 0"] { #expect(try drawing("M0 0A\(radii) 30 1 1 100 100L0 100z") == line, "\(radii)") }
        // So flat that it is a line too. Its centre is too far off to find it from there.
        for radius in ["1e12", "1e20", "1e300"] {
            #expect(try drawing("M0 0A\(radius) \(radius) 0 0 1 100 100L0 100z") == line, "\(radius)")
        }
        let half = try drawing("M10 50A40 40 0 0 1 90 50")
        for radii in ["1 1", "39.9 39.9", "1e-300 1e-300", "-40 -40", "-1 1"] {
            #expect(try drawing("M10 50A\(radii) 0 0 1 90 50") == half, "\(radii)")
        }
        // Grown in proportion, to 40 by 20.
        #expect(try drawing("M10 50A2 1 0 0 1 90 50") == drawing("M10 50A40 20 0 0 1 90 50"))
        #expect(Self.image(TestLogo.file("<path d='M50 50A30 30 0 1 1 50 50'/>")) == nil)
        #expect(Self.image(TestLogo.file("<path d='M50 50a30 30 0 1 1 0 0'/>")) == nil)
        #expect(try drawing("M0 0A30 30 0 1 1 0 0L100 100L0 100z") == line)
    }

    /// The attributes real files have on their root, a byte order mark, and an XML declaration.
    @Test func theRootsUsualAttributesAreTaken() {
        let root = "xmlns:xlink='http://www.w3.org/1999/xlink' version='1.2' baseProfile='tiny-ps' id='a' class='b' "
            + "xmlns:tool='https://tool.example/' x='0px' y='0px' width='100%' height='24.5mm' xml:space='preserve' fill='#c00' fill-rule='evenodd'"
        let file = TestLogo.file(Self.shape, root: root)
        for start in ["", "\u{FEFF}", "<?xml version=\"1.0\"?>\n", "<?xml version='1.0' encoding='utf-8' standalone='no'?>\r\n",
                      "\u{FEFF}<?xml version=\"1.0\" encoding=\"UTF-8\"?><!-- Made by hand -->\n"] {
            #expect(Self.image(Data(start.utf8) + file) != nil, "\(start)")
        }
    }

    /// The root has a size and no `viewBox`, which means a `viewBox` of that size from 0, 0.
    @Test(arguments: [("50", "50"), ("50px", " 50 "), ("200", "100"), ("0.5", "5e1")])
    func aSizeStandsInForAMissingViewBox(width: String, height: String) throws {
        func drawing(_ viewBox: String?, _ root: String) throws -> [UInt8] {
            let shapes = "<rect width='.4' height='30' fill='red'/><circle cx='20' cy='20' r='15'/>"
            let image = try #require(Self.image(TestLogo.file(shapes, viewBox: viewBox, root: root)))
            return try Self.pixels(allColors: true) { $0.draw(image, in: CGRect(x: 0, y: 0, width: 120, height: 120)) }
        }
        let size = "width='\(width)' height='\(height)'", plain = [width, height].map { $0.replacing("px", with: "") }
        let expected = try drawing("0 0 \(plain[0]) \(plain[1])", "")
        #expect(try drawing(nil, size) == expected)
        #expect(try drawing(nil, size + " x='9' y='9'") == expected, "The root's place on a page counts for nothing")
        #expect(try drawing("0 0 100 100", size) != expected, "A viewBox comes first")
    }

    @Test(arguments: [
        "", "width='50'", "height='50'", "width='0' height='50'", "width='50' height='0'", "width='-50' height='50'",
        "width='100%' height='100%'", "width='50mm' height='50mm'", "width='50' height='5em'", "width='auto' height='50'",
        "width='' height='50'", "width='50 50' height='50'", "width='1e999' height='50'", "width='nan' height='50'",
        "width='1e-320' height='1e-320'", "width='50' height='50' viewBox=''", "width='50' height='50' viewBox='0 0 0 50'",
    ])
    func aSizeThatIsNotTwoPlainLengthsIsNoViewBox(root: String) {
        #expect(CompanyLogoFile(TestLogo.file("<rect width='9' height='9'/>", viewBox: nil, root: root)) == nil)
    }

    /// Whatever such an attribute says, also where any other would refuse the file, and on every element taken.
    @Test func dataAttributesAreIgnored() throws {
        let data = "data-name='Size \u{2013} 1' data-a.b='url(https://logo.example/a.svg)' data-='&lt;script>'"
        let body = "<title \(data)>a</title><desc \(data)/><defs \(data)><clipPath id='a' \(data)><rect width='50' height='50' \(data)/>"
            + "</clipPath></defs><g clip-path='url(#a)' \(data)><path d='M0 0h9v9z' \(data)/><polygon points='0 0 9 9 0 9' \(data)/>"
            + "<circle r='50' \(data)/><ellipse rx='50' ry='20' \(data)/></g>"
        func drawing(_ body: String, _ root: String) throws -> [UInt8] {
            let image = try #require(Self.image(TestLogo.file(body, root: root)))
            return try Self.pixels { $0.draw(image, in: CGRect(x: 0, y: 0, width: 120, height: 120)) }
        }
        #expect(try drawing(body, data) == drawing(body.replacing(data, with: ""), ""))
        for near in ["data='a'", "dataname='a'", "Data-name='a'", "xdata-name='a'"] {
            #expect(CompanyLogoFile(TestLogo.file("<g \(near)/>" + Self.shape)) == nil, "\(near)")
        }
    }

    // MARK: Clips

    /// Each with points of the drawing it paints and points it leaves white. The square `a` is the top left quarter.
    private static let clips: [(name: String, body: String, painted: [(Int, Int)], white: [(Int, Int)])] = [
        ("over the whole canvas", "<clipPath id='b'><path d='M0 0h100v100H0z'/></clipPath><g clip-path='url(#b)'>\(shape)</g>",
         [(0, 0), (119, 0), (0, 119), (119, 119), (60, 60)], []),
        ("cuts a shape", "<g clip-path='url(#a)'>\(shape)</g>", [(0, 0), (59, 59)], [(60, 30), (30, 60), (90, 90)]),
        ("on the shape itself", "<rect clip-path='url(#a)' width='100' height='100'/>", [(59, 59)], [(60, 30), (30, 60)]),
        ("not on what comes after", "<g clip-path='url(#a)'/><rect y='50' width='100' height='50'/>", [(90, 90)], [(30, 30)]),
        ("defined after its use", "<g clip-path='url(#z)'>\(shape)</g><clipPath id='z'><rect width='50' height='50'/></clipPath>",
         [(59, 59)], [(60, 30), (30, 60)]),
        ("in a group that is moved and scaled", "<g transform='translate(50 50) scale(.5)'><g clip-path='url(#a)'>\(shape)</g></g>",
         [(61, 61), (88, 88)], [(58, 58), (92, 70), (70, 92)]),
        ("with the element's own transform", "<g transform='translate(50 50)' clip-path='url(#a)'>\(shape)</g>",
         [(61, 61), (118, 118)], [(58, 90), (30, 30)]),
        ("in a group that is turned", "<g transform='rotate(45 50 50)'><g clip-path='url(#a)'>\(shape)</g></g>",
         [(60, 57), (60, 5), (30, 25), (90, 25)], [(60, 63), (20, 50), (100, 50)]),
        ("defined in a group that is moved, which doesn't move it",
         "<g transform='translate(50 50)'><clipPath id='b'><rect width='50' height='50'/></clipPath></g><g clip-path='url(#b)'>\(shape)</g>",
         [(5, 5), (59, 59)], [(60, 30), (90, 90)]),
        ("its rectangle moved", "<clipPath id='b'><rect transform='translate(50)' width='50' height='50'/></clipPath><g clip-path='url(#b)'>\(shape)</g>",
         [(61, 30), (118, 58)], [(58, 30), (90, 61)]),
        ("one in another", "<clipPath id='b'><rect x='25' y='25' width='75' height='75'/></clipPath><g clip-path='url(#a)'><g clip-path='url(#b)'>\(shape)</g></g>",
         [(31, 31), (58, 58)], [(28, 45), (45, 28), (62, 45), (90, 90)]),
        ("two that don't meet", "<clipPath id='b'><rect x='60' width='40' height='99'/></clipPath><rect y='90' width='100' height='10'/>"
            + "<g clip-path='url(#a)'><g clip-path='url(#b)'>\(shape)</g></g>", [(60, 115)], [(30, 30), (90, 30), (65, 30)]),
        ("in a faded group with one shape", "<rect width='50' height='100'/><g opacity='.999' clip-path='url(#a)'><rect width='100' height='100' fill='black'/></g>",
         [(30, 30), (30, 90)], [(90, 30), (90, 90)]),
        ("a polygon, wound the other way", "<clipPath id='b' clipPathUnits='userSpaceOnUse'><title>a</title><polygon points='0,0 0,50 50,50 50,0'/></clipPath><g clip-path='url(#b)'>\(shape)</g>",
         [(59, 59)], [(60, 30), (30, 60)]),
        ("whatever its rectangle's paint", "<clipPath id='b'><rect fill='none' opacity='0' width='50' height='50'/></clipPath><g clip-path='url(#b)'>\(shape)</g>",
         [(59, 59)], [(60, 30), (30, 60)]),
        ("lines that add up with rounding", "<clipPath id='b'><path d='m.1 .1h49.7v49.7h-49.7v-49.7z'/></clipPath><g clip-path='url(#b)'>\(shape)</g>",
         [(30, 30)], [(61, 30), (30, 61)]),
        ("in the large units of a group that scales down",
         "<clipPath id='b'><rect width='20000' height='10000'/></clipPath><g transform='scale(.005)' clip-path='url(#b)'><rect width='20000' height='20000'/></g>",
         [(5, 5), (118, 58)], [(5, 61), (118, 118)]),
    ]

    @Test(arguments: clips.indices)
    func aClipCutsWhatIsInIt(index: Int) throws {
        let (name, body, painted, white) = Self.clips[index]
        let image = try #require(
            Self.image(TestLogo.file("<defs><clipPath id='a'><rect width='50' height='50'/></clipPath></defs>" + body)), "\(name)")
        for (x, y) in painted { #expect(try Self.color(image, x, y) == "000000", "\(name) at \(x), \(y)") }
        for (x, y) in white { #expect(try Self.color(image, x, y) == "ffffff", "\(name) at \(x), \(y)") }
    }

    /// A clip over the whole canvas changes no pixel, faded groups and edges among them, wherever the `viewBox` is.
    @Test func aClipOverTheWholeCanvasChangesNothing() throws {
        let shapes = "<g opacity='.6'><circle cx='40' cy='2030' r='28.3' fill='red'/><path d='M1 1990L77 2080 3 2071z'/></g>"
        func drawing(_ body: String) throws -> [UInt8] {
            let image = try #require(Self.image(TestLogo.file(body, viewBox: "-3.7 1990.1 83.3 91.7")))
            return try Self.pixels(allColors: true) { $0.draw(image, in: CGRect(x: 0, y: 0, width: 120, height: 120)) }
        }
        let clip = "<clipPath id='a'><path d='M-3.7 1990.1h83.3v91.7h-83.3z'/></clipPath>"
        let cut = try drawing(clip + "<g clip-path='url(#a)'>\(shapes)</g>")
        #expect(try cut == drawing(shapes))
    }

    /// A clip that isn't one rectangle, or a reference that names no such clip.
    @Test(arguments: [
        // Missing, itself, a ring, not a clip, two of the same name, or named another way
        "<g clip-path='url(#b)'/>", "<clipPath id='b' clip-path='url(#b)'>\(shape)</clipPath><g clip-path='url(#b)'/>",
        "<clipPath id='b'><rect clip-path='url(#b)' width='9' height='9'/></clipPath><g clip-path='url(#b)'/>",
        "<clipPath id='b'><rect clip-path='url(#c)' width='9' height='9'/></clipPath><clipPath id='c'><rect clip-path='url(#b)' width='9' height='9'/></clipPath><g clip-path='url(#b)'/>",
        "<clipPath id='b'><rect id='c' width='9' height='9'/></clipPath><g clip-path='url(#c)'/>", "<g id='b' clip-path='url(#b)'/>",
        "<clipPath id='a'>\(shape)</clipPath><g clip-path='url(#a)'/>", "<g id='a'/><g clip-path='url(#a)'/>",
        "<g clip-path='url(#A)'/>", "<g clip-path='url( #a )'/>", "<g clip-path='url(\"#a\")'/>", "<g clip-path='url(#a) '/>", "<g clip-path='url(#a'/>",
        "<g clip-path='url(#)'/>", "<g clip-path='URL(#a)'/>", "<g clip-path='#a'/>", "<g clip-path=''/>", "<g clip-path='none'/>",
        "<g clip-path='url(#a) url(#a)'/>", "<g clip-path='url(a.svg#a)'/>", "<g clip-path='url(https://logo.example/a.svg#a)'/>",
        "<g clip-path='inset(0)'/>", "<g clip-path='url(#%61)'/>", "<g clip-path='url(#\u{E9})'/>", "<title clip-path='url(#a)'>a</title>",
        "<defs clip-path='url(#a)'/>",
        // In the clip
        "<clipPath id='b'/>", "<clipPath id='b'><title>a</title></clipPath>", "<clipPath id='b'>\(shape)\(shape)</clipPath>",
        "<clipPath id='b'><g>\(shape)</g></clipPath>", "<clipPath id='b'><clipPath>\(shape)</clipPath></clipPath>",
        "<clipPath id='b'><use href='#a'/></clipPath>", "<clipPath id='b'><circle r='9'/></clipPath>", "<clipPath id='b'><circle r='.001'/></clipPath>",
        "<clipPath id='b'><rect/></clipPath>", "<clipPath id='b'><rect width='9'/></clipPath>", "<clipPath id='b'><path d=''/></clipPath>",
        "<clipPath id='b'><path d='M0 0h9v9z'/></clipPath>", "<clipPath id='b'><path d='M0 0h9v9H1z'/></clipPath>",
        "<clipPath id='b'><path d='M0 0h9v9H0zM20 20h9v9h-9z'/></clipPath>", "<clipPath id='b'><path d='M0 0L9 9H0L9 0z'/></clipPath>",
        "<clipPath id='b'><path d='M0 0h4h5v9H0z'/></clipPath>", "<clipPath id='b'><path d='M0 0C1 0 8 0 9 0V9H0z'/></clipPath>",
        "<clipPath id='b' clipPathUnits='objectBoundingBox'>\(shape)</clipPath>", "<clipPath id='b' transform='scale(2)'>\(shape)</clipPath>",
        "<clipPath id='b' opacity='1'>\(shape)</clipPath>", "<clipPath id='b'><script/></clipPath>",
        // Too far away once it is placed
        "<clipPath id='b'><rect width='1000' height='1000'/></clipPath><g transform='scale(100)' clip-path='url(#b)'/>",
        "<g transform='translate(1e8)' clip-path='url(#a)'/>",
        "<clipPath id='b'><rect width='20000' height='10000'/></clipPath><g clip-path='url(#b)'/>",
        "<clipPath id='b'><rect width='1e12' height='9'/></clipPath>",
    ])
    func aClipThatIsNotOneRectangleInTheFileRefusesIt(body: String) {
        let start = "<defs><clipPath id='a'>\(Self.shape)</clipPath></defs><g clip-path='url(#a)'>\(Self.shape)</g>"
        #expect(CompanyLogoFile(TestLogo.file(start)) != nil)
        #expect(CompanyLogoFile(TestLogo.file(start + body)) == nil)
        #expect(CompanyLogoFile(TestLogo.file(body + start)) == nil, "Before the rest")
    }

    // MARK: Gradients

    private static let blackToWhite = "<stop stop-color='#000'/><stop offset='1' stop-color='#fff'/>"

    /// Each fills the whole drawing by the gradient `a`, with the grey it has at points of the drawing, from 0 to 255. Along the
    /// middle of a row, the pixel at 30 is 25.4 units from the left, the one at 60 is 50.4 and the one at 90 is 75.4.
    private static let gradients: [(name: String, body: String, greys: [(x: Int, y: Int, grey: Int)])] = [
        ("linear", "<linearGradient id='a'>\(blackToWhite)</linearGradient>\(filled)", [(30, 5, 65), (60, 60, 129), (90, 115, 192)]),
        ("linear, down", "<linearGradient id='a' x2='0' y2='100%'>\(blackToWhite)</linearGradient>\(filled)", [(5, 30, 65), (60, 60, 129), (115, 90, 192)]),
        ("defined after its use", "\(filled)<defs><linearGradient id='a'>\(blackToWhite)</linearGradient></defs>", [(60, 60, 129)]),
        ("in the shape's units", "<linearGradient id='a' gradientUnits='userSpaceOnUse' x1='50' x2='100px'>\(blackToWhite)</linearGradient>\(filled)",
         [(30, 60, 0), (60, 60, 2), (90, 60, 130)]),
        ("in parts of the drawing", "<linearGradient id='a' gradientUnits='userSpaceOnUse' x1='50%'>\(blackToWhite)</linearGradient>\(filled)",
         [(30, 60, 0), (90, 60, 130)]),
        ("in the box around the shape", "<linearGradient id='a'>\(blackToWhite)</linearGradient><rect x='50' width='50' height='50' fill='url(#a)'/>",
         [(60, 30, 2), (90, 30, 130), (30, 30, 255)]),
        ("in the box around a curve", "<linearGradient id='a' x2='0' y2='1'>\(blackToWhite)</linearGradient><path fill='url(#a)' d='M0 0C0 133.33 100 133.33 100 0zM90 90'/>",
         [(60, 30, 65), (60, 60, 129), (60, 90, 192)]),
        ("in a group's shapes, each in its own box", "<linearGradient id='a'>\(blackToWhite)</linearGradient><g fill='url(#a)'>"
            + "<rect width='50' height='50'/><rect x='50' y='50' width='50' height='50'/></g>", [(30, 30, 130), (90, 90, 130)]),
        ("moved with its shape", "<linearGradient id='a'>\(blackToWhite)</linearGradient><rect transform='translate(100) scale(-1 1)' width='100' height='100' fill='url(#a)'/>",
         [(30, 60, 190), (90, 60, 63)]),
        ("turned", "<linearGradient id='a' gradientTransform='rotate(90)'>\(blackToWhite)</linearGradient>\(filled)", [(5, 30, 65), (115, 90, 192)]),
        ("its transforms, the last first", "<linearGradient id='a' gradientTransform='translate(.5) scale(.5)'>\(blackToWhite)</linearGradient>\(filled)",
         [(30, 60, 0), (90, 60, 130)]),
        ("pad", "<linearGradient id='a' x1='.4' x2='.6' spreadMethod='pad'><stop stop-color='#333'/><stop offset='1' stop-color='#ccc'/></linearGradient>\(filled)",
         [(30, 60, 0x33), (90, 60, 0xCC)]),
        ("repeat", "<linearGradient id='a' x2='.5' spreadMethod='repeat'>\(blackToWhite)</linearGradient>\(filled)", [(30, 60, 130), (75, 60, 66), (90, 60, 130), (105, 60, 193)]),
        ("reflect", "<linearGradient id='a' x2='.5' spreadMethod='reflect'>\(blackToWhite)</linearGradient>\(filled)", [(30, 60, 130), (75, 60, 189), (105, 60, 62)]),
        ("reflect, before its start", "<linearGradient id='a' x1='.5' spreadMethod='reflect'>\(blackToWhite)</linearGradient>\(filled)", [(15, 60, 189), (45, 60, 62)]),
        ("radial", "<radialGradient id='a'>\(blackToWhite)</radialGradient>\(filled)", [(60, 60, 3), (90, 60, 130), (60, 30, 125), (3, 3, 255)]),
        ("radial, in the shape's units", "<radialGradient id='a' gradientUnits='userSpaceOnUse' cx='0' cy='0' r='100'>\(blackToWhite)</radialGradient>\(filled)",
         [(60, 0, 129), (0, 90, 192), (118, 118, 255)]),
        ("radial, in parts of the drawing", "<radialGradient id='a' gradientUnits='userSpaceOnUse' cx='0%' cy='0%' r='50%'>\(blackToWhite)</radialGradient>\(filled)",
         [(30, 0, 130)]),
        ("radial, repeated", "<radialGradient id='a' cx='0' cy='0' r='.5' spreadMethod='repeat'>\(blackToWhite)</radialGradient>\(filled)", [(30, 0, 130), (90, 0, 130), (105, 0, 193)]),
        // From 25 to the circle's edges at 0 and 100.
        ("radial, from a focus", "<radialGradient id='a' fx='.25'>\(blackToWhite)</radialGradient>\(filled)", [(15, 60, 123), (60, 60, 86), (90, 60, 171)]),
        ("one stop", "<linearGradient id='a'><stop offset='.5' stop-color='#456'/></linearGradient>\(filled)", [(30, 60, 0x44), (90, 60, 0x44)]),
        ("stops at one place, and one before the last", "<linearGradient id='a'><stop stop-color='#333'/><stop offset='50%' stop-color='#333'/><stop offset='.5' stop-color='#ccc'/>"
            + "<stop offset='.2' stop-color='#999'/></linearGradient>\(filled)", [(30, 60, 0x33), (57, 60, 0x33), (63, 60, 0x99)]),
        ("stops from 0 to 1 only", "<linearGradient id='a'><stop offset='-3' stop-color='#000'/><stop offset='300%' stop-color='#fff'/></linearGradient>\(filled)", [(60, 60, 129)]),
        ("a stop's opacity", "<linearGradient id='a'><stop stop-opacity='0'/><stop offset='1'/></linearGradient>\(filled)", [(30, 60, 190), (90, 60, 63)]),
        ("a colour that fades keeps its own", "<linearGradient id='a'><stop stop-color='#fff' stop-opacity='0'/><stop offset='1' stop-color='#000'/></linearGradient>"
            + "<rect width='100' height='100'/>\(filled)", [(60, 60, 64)]),
        ("faded by its shape and group", "<linearGradient id='a'><stop/></linearGradient><g opacity='.5'><rect width='100' height='100' fill='url(#a)' fill-opacity='.8' opacity='.5'/></g>",
         [(60, 60, 204)]),
        ("its ends at one point, which is the last colour", "<linearGradient id='a' x2='0' spreadMethod='repeat'><stop/><stop offset='1' stop-color='#777'/></linearGradient>\(filled)", [(30, 60, 0x77)]),
        ("a radius of 0, the same", "<radialGradient id='a' r='0'><stop/><stop offset='1' stop-color='#777'/></radialGradient>\(filled)", [(60, 60, 0x77)]),
        ("a radius far larger than the drawing", "<radialGradient id='a' cx='-9999' r='9999.5'><stop stop-color='#555'/><stop offset='1' stop-color='#777'/></radialGradient>\(filled)",
         [(30, 60, 0x77), (90, 60, 0x77)]),
        ("stops from another", "<linearGradient id='a' href='#b'/><linearGradient id='b'>\(blackToWhite)</linearGradient>\(filled)", [(30, 60, 65)]),
        ("stops from one of the other kind, and not where it lies", "<radialGradient id='b' cx='0' spreadMethod='repeat'>\(blackToWhite)</radialGradient>"
            + "<linearGradient id='a' x2='.5' xlink:href='#b'/>\(filled)", [(30, 60, 130), (90, 60, 130)]),
        ("all it doesn't say from another", "<linearGradient id='b' gradientUnits='userSpaceOnUse' x1='9' x2='50' spreadMethod='reflect' gradientTransform='translate(50)'>\(blackToWhite)</linearGradient>"
            + "<linearGradient id='a' x1='0' href='#b'/>\(filled)", [(30, 60, 125), (90, 60, 130)]),
        ("its own stops and transform before another's", "<linearGradient id='b' gradientTransform='scale(9)'><stop stop-color='red'/></linearGradient>"
            + "<linearGradient id='a' gradientTransform='scale(1)' href='#b'>\(blackToWhite)</linearGradient>\(filled)", [(30, 60, 65)]),
        ("in a shape with no height or width", "<linearGradient id='a'>\(blackToWhite)</linearGradient><rect x='50' width='50' height='100'/>"
            + "<path fill='url(#a)' d='M20 0V100M20 0'/><path fill='url(#a)' d='M0 20H100'/>", [(24, 60, 255), (30, 24, 255), (90, 60, 0)]),
        ("with text", "<linearGradient id='a' data-name='b'><title>c</title><stop id='d' class='e'/><desc>f</desc></linearGradient>\(filled)", [(60, 60, 0)]),
    ]

    private static let filled = "<rect width='100' height='100' fill='url(#a)'/>"

    @Test(arguments: gradients.indices)
    func aGradientHasItsColours(index: Int) throws {
        let (name, body, greys) = Self.gradients[index]
        let image = try #require(Self.image(TestLogo.file(body, root: "xmlns:xlink='http://www.w3.org/1999/xlink'")), "\(name) was refused")
        for (x, y, grey) in greys {
            let color = try Self.color(image, x, y), red = try #require(Int(color.prefix(2), radix: 16))
            #expect(abs(red - grey) <= 2, "\(name) at \(x), \(y): \(color)")
        }
    }

    /// Red, green and blue change each on its own.
    @Test func aGradientMixesEachPartOfItsColours() throws {
        let body = "<linearGradient id='a'><stop stop-color='#f08000'/><stop offset='1' stop-color='rgb(0,128,255)'/></linearGradient>" + Self.filled
        let image = try #require(Self.image(TestLogo.file(body)))
        #expect(try Self.color(image, 0, 60) == "ef8001" && Self.color(image, 119, 60) == "0180fe")
        #expect(try ["77807f", "778080", "768080", "778081"].contains(Self.color(image, 60, 60)))
    }

    /// A gradient the reader doesn't know, or a reference that names none.
    @Test(arguments: [
        // Missing, not a gradient, two of the same name, or named another way
        "<g fill='url(#b)'/>", "<rect id='b' fill='url(#b)'/>", "<clipPath id='b'>\(shape)</clipPath><g fill='url(#b)'/>", "<linearGradient id='a'><stop/></linearGradient>",
        "<g clip-path='url(#a)'/>", "<g fill='url(#A)'/>", "<g fill='url(#a) #fff'/>", "<g fill='url(#a) none'/>", "<g fill='url(\"#a\")'/>", "<g fill='#a'/>",
        "<g fill='url(https://logo.example/a.svg#a)'/>", "<g fill='url(a.svg#a)'/>", "<g stroke='url(#a)'/>",
        // From another: missing, itself, a ring, two steps, not a gradient, one with no stops, elsewhere
        "<linearGradient href='#b'/>", "<linearGradient id='b' href='#b'/>\(paint)", "<linearGradient id='b' href='#c'/><linearGradient id='c' href='#b'/>\(paint)",
        "<linearGradient id='b' href='#c'/><linearGradient id='c' href='#a'/>\(paint)", "<g id='c'/><linearGradient id='b' href='#c'/>\(paint)",
        "<linearGradient href='https://logo.example/a.svg#a'/>", "<linearGradient href='a'/>", "<linearGradient href='url(#a)'/>", "<linearGradient href=''/>",
        "<linearGradient href='#a' xlink:href='#a'/>",
        // Its attributes and stops
        "<linearGradient id='b'/>", "<radialGradient><title>a</title></radialGradient>", "<linearGradient gradientUnits='a'><stop/></linearGradient>",
        "<linearGradient spreadMethod='a'><stop/></linearGradient>", "<linearGradient x1='1em'><stop/></linearGradient>", "<linearGradient x1=''><stop/></linearGradient>",
        "<linearGradient cx='1'><stop/></linearGradient>", "<radialGradient x1='1'><stop/></radialGradient>", "<radialGradient r='-1'><stop/></radialGradient>",
        "<radialGradient fr='0'><stop/></radialGradient>", "<linearGradient fill='red'><stop/></linearGradient>", "<linearGradient opacity='1'><stop/></linearGradient>",
        "<linearGradient gradientTransform='scale(0)'><stop/></linearGradient>", "<linearGradient gradientTransform='skewX(9)'><stop/></linearGradient>",
        "<linearGradient transform='scale(1)'><stop/></linearGradient>", "<linearGradient style='a'><stop/></linearGradient>", "<stop/>", "<g><stop/></g>",
        "<linearGradient><stop offset='a'/></linearGradient>", "<linearGradient><stop offset='1px'/></linearGradient>", "<linearGradient><stop stop-color='a'/></linearGradient>",
        "<linearGradient><stop stop-color='url(#a)'/></linearGradient>", "<linearGradient><stop stop-color='none'/></linearGradient>", "<linearGradient><stop stop-color='currentColor'/></linearGradient>",
        "<linearGradient><stop stop-opacity='50%'/></linearGradient>", "<linearGradient><stop style='stop-color:red'/></linearGradient>", "<linearGradient><stop><stop/></stop></linearGradient>",
        "<linearGradient><stop/><animate/></linearGradient>", "<linearGradient><rect/></linearGradient>", "<linearGradient><linearGradient><stop/></linearGradient></linearGradient>",
        "<clipPath id='b'><linearGradient><stop/></linearGradient>\(shape)</clipPath>", "<rect><linearGradient><stop/></linearGradient></rect>",
        // A focus on the circle or outside it, where the versions of SVG differ
        "<radialGradient id='b' fx='1'><stop/></radialGradient>\(paint)", "<radialGradient id='b' fx='2'><stop/></radialGradient>\(paint)",
        // Where rounding would show: too small, too far, with axes that nearly meet, or with parts that cancel
        "<linearGradient id='b' x2='1e-9'><stop/></linearGradient>\(paint)", "<linearGradient id='b' x2='1e-300'><stop/></linearGradient>\(paint)",
        "<radialGradient id='b' r='1e-9'><stop/></radialGradient>\(paint)", "<linearGradient id='b' x1='1e12' x2='2e12'><stop/></linearGradient>\(paint)",
        "<linearGradient id='b' x1='-1e308' x2='1e308'><stop/></linearGradient>\(paint)", "<radialGradient id='b' r='1e308' cx='1e308'><stop/></radialGradient>\(paint)",
        "<linearGradient id='b' gradientTransform='matrix(1 1 1 1.0000001 0 0)'><stop/></linearGradient>\(paint)",
        "<linearGradient id='b' gradientTransform='translate(1e10) translate(-1e10)'><stop/></linearGradient>\(paint)",
    ])
    func aGradientOutsideTheListRefusesTheFile(body: String) {
        let root = "xmlns:xlink='http://www.w3.org/1999/xlink'", start = "<linearGradient id='a'><stop/></linearGradient>" + Self.filled
        #expect(CompanyLogoFile(TestLogo.file(start, root: root)) != nil)
        #expect(CompanyLogoFile(TestLogo.file(start + body, root: root)) == nil)
        #expect(CompanyLogoFile(TestLogo.file(body + start, root: root)) == nil, "Before the rest")
    }

    private static let paint = "<rect width='100' height='100' fill='url(#b)'/>"

    @Test func theStopsAndGradientsAreBounded() {
        func stops(_ count: Int) -> Data {
            TestLogo.file("<linearGradient id='a'>" + String(repeating: "<stop/>", count: count) + "</linearGradient>" + Self.filled)
        }
        #expect(Self.read(stops(CompanyLogoFile.stopLimit)) != nil)
        #expect(Self.read(stops(CompanyLogoFile.stopLimit + 1)) == nil)
        // Each shape's 4 lines count too.
        let most = CompanyLogoFile.lineLimit / (CompanyLogoFile.gradientLines + 4)
        func shapes(_ count: Int) -> Data { TestLogo.file("<linearGradient id='a'><stop/></linearGradient>" + String(repeating: Self.filled, count: count)) }
        #expect(Self.read(shapes(most)) != nil)
        #expect(Self.read(shapes(most + 1)) == nil)
    }

    // MARK: Strokes

    /// Each on `<path d='M0 0h50v50h-50z'/>`, which isn't a rectangle to the reader.
    @Test(arguments: [
        "stroke='none'", "stroke-width='3'", "stroke-width='0' stroke='red'", "stroke-width='0px'", "stroke='red' stroke-opacity='0'", "stroke-linejoin='round'", "stroke-linejoin='bevel'",
        "stroke-linecap='round'", "stroke-miterlimit='2'", "stroke-dasharray='1 2'", "stroke-dasharray='none' stroke-dashoffset='1'", "stroke='none' stroke-width='9' stroke-linejoin='miter'",
    ])
    func anAttributeOfNoStrokeChangesNothing(attributes: String) throws {
        func drawing(_ body: String, _ root: String = "") throws -> [UInt8] {
            let image = try #require(Self.image(TestLogo.file(body, root: root)))
            return try Self.pixels { $0.draw(image, in: CGRect(x: 0, y: 0, width: 120, height: 120)) }
        }
        let path = "<path d='M0 0h50v50h-50z'/>", expected = try drawing(path)
        #expect(try drawing("<path \(attributes) d='M0 0h50v50h-50z'/>") == expected)
        #expect(try drawing("<g \(attributes)>\(path)</g>") == expected)
        #expect(try drawing(path, attributes) == expected)
    }

    /// Each with points of the drawing and their colours.
    private static let strokes: [(attributes: String, colors: [(Int, Int, String)])] = [
        // From 15 to 25 units and from 65 to 75
        ("stroke='red' stroke-width='10'", [(16, 60, "ffffff"), (20, 60, "ff0000"), (28, 60, "ff0000"), (32, 60, "000000"), (60, 60, "000000"), (80, 60, "ff0000"), (92, 60, "ffffff"), (19, 19, "ff0000")]),
        ("stroke='red'", [(23, 60, "ff8080"), (26, 60, "000000")]), ("stroke='red' stroke-width='10' stroke-opacity='.5'", [(20, 60, "ff8080"), (28, 60, "800000")]),
        ("stroke='red' stroke-width='10' fill='none' stroke-miterlimit='1.5'", [(20, 60, "ff0000"), (60, 60, "ffffff")]),
        // As a whole: the fill doesn't show through the stroke.
        ("stroke='red' stroke-width='10' opacity='.5'", [(20, 60, "ff8080"), (28, 60, "ff8080"), (60, 60, "808080")]),
        // No room is left in the middle.
        ("stroke='red' stroke-width='60'", [(60, 60, "ff0000"), (2, 2, "ff0000"), (110, 110, "ff0000")]),
        ("stroke='red' stroke-width='10' transform='scale(1 .5)'", [(28, 30, "ff0000"), (60, 13, "ff0000"), (60, 17, "000000")]),
    ]

    @Test(arguments: strokes.indices)
    func aRectanglesStrokeIsDrawn(index: Int) throws {
        let (attributes, colors) = Self.strokes[index]
        let image = try #require(Self.image(TestLogo.file("<rect x='20' y='20' width='50' height='50' \(attributes)/>")))
        for (x, y, color) in colors {
            let drawn = try Self.color(image, x, y)
            #expect(try Self.near(drawn, color), "\(attributes) at \(x), \(y): \(drawn)")
        }
    }

    /// Whether each part of two colours is within 6 of the other.
    private static func near(_ one: String, _ other: String) throws -> Bool {
        let (one, other) = (try #require(Int(one, radix: 16)), try #require(Int(other, radix: 16)))
        return [16, 8, 0].allSatisfy { abs(one >> $0 & 0xFF - other >> $0 & 0xFF) <= 6 }
    }

    /// A group's stroke is on each rectangle in it. One with no width has none, as SVG has it.
    @Test func aGroupsStrokeIsOnItsRectangles() throws {
        let body = "<g stroke='red' stroke-width='10' fill='none'><rect x='20' y='20' width='50' height='50'/><rect x='90' width='0' height='100'/></g>"
        let image = try #require(Self.image(TestLogo.file(body)))
        #expect(try Self.color(image, 24, 60) == "ff0000" && Self.color(image, 108, 60) == "ffffff")
    }

    /// Any other stroke that would show refuses the file, and so does a value the reader doesn't know, also where nothing is stroked.
    @Test(arguments: [
        "<path stroke='red' d='M0 0h9v9H0z'/>", "<polygon stroke='red' points='0 0 9 0 9 9'/>", "<circle stroke='red' r='9'/>", "<ellipse stroke='red' rx='9' ry='5'/>",
        "<g stroke='red'><circle r='9'/></g>", "<g stroke='red' stroke-width='0'><circle r='9' stroke-width='1'/></g>",
        "<rect width='9' height='9' stroke='red' stroke-linejoin='round'/>", "<rect width='9' height='9' stroke='red' stroke-linejoin='bevel'/>",
        "<rect width='9' height='9' stroke='red' stroke-miterlimit='1.4'/>", "<rect width='9' height='9' stroke='red' stroke-dasharray='1'/>",
        "<rect width='9' height='9' stroke='red' stroke-width='1e6'/>", "<g stroke='a'/>", "<g stroke=''/>", "<g stroke='currentColor'/>", "<g stroke-width='-1'/>", "<g stroke-width='1%'/>",
        "<g stroke-width='a'/>", "<g stroke-opacity='a'/>", "<g stroke-linejoin='arcs'/>", "<g stroke-linecap='a'/>", "<g stroke-miterlimit='.5'/>", "<g stroke-miterlimit='a'/>",
        "<g vector-effect='non-scaling-stroke'/>", "<defs stroke='red'/>",
    ])
    func anyOtherStrokeRefusesTheFile(body: String) {
        #expect(CompanyLogoFile(TestLogo.file(Self.shape + body)) == nil)
    }

    // MARK: Gzip

    /// `data` as a gzip file, with what `flags` say comes before its bytes.
    static func gzipped(_ data: Data, flags: UInt8 = 0, extra: [UInt8] = [], length: Int? = nil) throws -> Data {
        let count = UInt32(truncatingIfNeeded: length ?? data.count)
        return try Data([0x1F, 0x8B, 8, flags, 0, 0, 0, 0, 0, 0xFF] + extra) + (data as NSData).compressed(using: .zlib)
            // The checksum isn't read.
            + Data([0, 0, 0, 0]) + Data((0..<4).map { UInt8(truncatingIfNeeded: count >> ($0 * 8)) })
    }

    @Test func aGzippedFileIsRead() throws {
        for (flags, extra) in [(0, []), (8, Array("a.svg\0".utf8)), (4, [3, 0, 1, 2, 3]), (2, [9, 9]), (0x1E, [1, 0, 7] + Array("a\0b\0".utf8) + [9, 9])] as [(UInt8, [UInt8])] {
            let image = try #require(Self.image(Self.gzipped(TestLogo.square, flags: flags, extra: extra)), "Flags \(flags)")
            #expect(try Self.color(image, 60, 60) == "00cc33")
        }
    }

    /// 24 MiB of spaces in a logo are about 24 KB packed. No more than the limit is unpacked, also of one that says it is small.
    @Test func aGzippedFileThatUnpacksToMoreThanTheLimitIsRefused() throws {
        func file(_ count: Int) -> Data { TestLogo.square + Data(repeating: 0x20, count: count - TestLogo.square.count) }
        let limit = CompanyLogoFile.byteLimit
        #expect(try Self.read(Self.gzipped(file(limit))) != nil)
        #expect(try Self.read(Self.gzipped(file(limit + 1))) == nil)
        let large = file(24 << 20)
        for length in [nil, limit, TestLogo.square.count, 1 << 32] {
            let packed = try Self.gzipped(large, length: length)
            #expect(packed.count < limit)
            #expect(Self.read(packed) == nil)
        }
    }

    @Test func aDamagedGzipFileIsRefused() throws {
        let whole = try Self.gzipped(TestLogo.square)
        for count in 2..<whole.count { #expect(CompanyLogoFile(whole.prefix(count)) == nil, "The first \(count) bytes") }
        #expect(CompanyLogoFile(whole + Data([0])) == nil, "More after it")
        #expect(try CompanyLogoFile(Self.gzipped(whole)) == nil, "Packed twice")
        #expect(try CompanyLogoFile(Self.gzipped(TestLogo.square, flags: 0x20)) == nil, "A flag nobody knows")
        for (flags, extra) in [(4, [0xFF, 0xFF]), (8, []), (0x10, [])] as [(UInt8, [UInt8])] {
            #expect(CompanyLogoFile(Data([0x1F, 0x8B, 8, flags, 0, 0, 0, 0, 0, 0xFF] + extra + [UInt8](repeating: 1, count: 20))) == nil, "Flags \(flags)")
        }
    }

    /// Whatever size a file claims, the drawing is 120 pixels a side, with the `viewBox` whole and in its middle.
    @Test func theDrawingIsAlwaysOneSize() throws {
        for size in ["", "width='1' height='1'", "width='100000' height='100000'", "width='9' height='90000'"] {
            let image = try #require(Self.image(TestLogo.file(Self.shape, root: size)))
            #expect(image.width == 120 && image.height == 120, "\(size)")
        }
        let shape = "<rect x='-10' y='1000' width='4000' height='2000'/>"
        let wide = try #require(Self.image(TestLogo.file(shape, viewBox: "-10,1000 4000 , 2000")))
        #expect(wide.width == 120 && wide.height == 120)
        for (x, y, color) in [(60, 60, "000000"), (1, 35, "000000"), (118, 85, "000000"), (60, 25, "ffffff"), (60, 95, "ffffff")] {
            #expect(try Self.color(wide, x, y) == color, "\(x), \(y)")
        }
    }

    /// The app fills shapes itself. The system's own fill, with smoothed edges, gives the same drawing but for a slight
    /// difference in the shades at an edge.
    @Test(arguments: ["evenodd", "nonzero"])
    func aFillIsTheSystemsOwn(rule: String) throws {
        // Lines that cross, a ring wound each way, level and upright edges on and between pixels, a sliver, and shapes
        // beyond each side.
        let outlines: [[(Double, Double)]] = [
            [(50, 3), (79, 92), (3, 37), (97, 37), (21, 92)], [(10, 10), (90, 10), (90, 90), (10, 90)],
            [(30, 30), (30, 70), (70, 70), (70, 30)], [(35, 35), (65, 35), (65, 65), (35, 65)],
            [(0, 0), (100, 0.7), (100, 2.1)], [(-900, 40), (50, 55.5), (900, 48)], [(60, -500), (71.3, 50), (66, 700)],
        ]
        for count in 1...outlines.count {
            let shown = outlines.prefix(count)
            let d = shown.map { "M" + $0.map { "\($0.0) \($0.1)" }.joined(separator: " ") + "z" }.joined()
            let path = CGMutablePath()
            for outline in shown {
                path.addLines(between: outline.map { CGPoint(x: $0.0, y: $0.1) })
                path.closeSubpath()
            }
            let differences = try Self.differences(d, path, rule: rule)
            #expect(differences.max() ?? 255 <= 64, "\(count) outlines")
            #expect(differences.filter { $0 > 32 }.count <= 40, "\(count) outlines")
        }
    }

    /// A curve is drawn as lines, short enough to look as smooth as the system's own, however large it is. No pixel may
    /// be off by more than 64 of 255. With 16 lines for each curve, the ones here were off by 102 to 255.
    @Test func aCurveIsAsSmoothAsTheSystemsOwn() throws {
        func point(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: x, y: y) }
        let oval = CGMutablePath()
        oval.move(to: point(0, 50))
        oval.addCurve(to: point(100, 50), control1: point(0, -16.667), control2: point(100, -16.667))
        oval.addCurve(to: point(0, 50), control1: point(100, 116.667), control2: point(0, 116.667))
        let wave = CGMutablePath()
        wave.move(to: point(0, 50))
        wave.addCurve(to: point(100, 50), control1: point(50, -30), control2: point(50, 130))
        wave.addLine(to: point(100, 100))
        wave.addLine(to: point(0, 100))
        let hill = CGMutablePath()
        hill.move(to: point(-300, 400))
        hill.addQuadCurve(to: point(400, 400), control: point(50, -360))
        var shapes = [
            ("oval", "M0 50C0 -16.667 100 -16.667 100 50C100 116.667 0 116.667 0 50z", oval),
            ("wave", "M0 50C50 -30 50 130 100 50V100H0z", wave), ("hill", "M-300 400Q50 -360 400 400z", hill),
        ]
        // The upper half of a circle whose top edge crosses the drawing.
        for radius in [300.0, 1_000] {
            let y = 30 + radius, control = radius * 0.5522847498
            let arc = CGMutablePath()
            arc.move(to: point(50 - radius, y))
            arc.addCurve(to: point(50, 30), control1: point(50 - radius, y - control), control2: point(50 - control, 30))
            arc.addCurve(to: point(50 + radius, y), control1: point(50 + control, 30), control2: point(50 + radius, y - control))
            shapes.append(("circle of radius \(radius)", "M\(50 - radius) \(y)C\(50 - radius) \(y - control) \(50 - control) 30 50 30"
                + "C\(50 + control) 30 \(50 + radius) \(y - control) \(50 + radius) \(y)z", arc))
        }
        for (name, d, path) in shapes {
            let largest = try Self.differences(d, path, rule: "nonzero").max() ?? 255
            #expect(largest <= 64, "\(name): \(largest)")
        }
    }

    /// The same files drawn by the system's own SVG renderer, with each construct in both fill rules. No part of a
    /// pixel's colour may be off by more than 64 of 255.
    @Test(arguments: ["evenodd", "nonzero"], [
        "<path d='M10 60C10 10 40 10 40 60S70 110 70 60 95 20 95 60L95 95H10z'/>",
        "<path d='M10 60c0-50 30-50 30 0s30 50 30 0l-60-30s40-40 80 60z'/>",
        "<path d='M5 50Q20 0 35 50T65 50 95 50L60 95t-40 0zM20 30q30 60 60 0t10 40z'/>",
        "<path d='M10 50A40 25 30 1 1 60 80A30 10 -70 0 0 90 20a9 40 15 01-60 10z'/>",
        "<path d='M20 20a30 30 0 1 0 40 0a5 5 0 1 0-40 0zM50 50A300 300 0 0 1 95 95A5 20 45 0 0 50 50'/>",
        "<circle cx='40' cy='55' r='33.3'/><circle cx='-400' cy='50' r='470'/>",
        "<ellipse cx='50' cy='50' rx='45' ry='12.5'/><ellipse cx='50' cy='300' rx='90' ry='230' fill='teal'/>",
        "<g transform='translate(10 -5) rotate(30 50 50)'><rect x='20' y='20' width='50' height='30'/>"
            + "<path transform='matrix(.8 .3 -.4 .9 20 5) scale(-1 1) translate(-90)' d='M20 20A30 20 0 1 1 60 60T80 10z' fill='olive'/></g>",
        "<g transform='scale(.3 1.2)'><circle cx='150' cy='40' r='38'/><polygon transform='rotate(-20)' points='100,60 200,90 120,130' fill='red'/></g>",
        "<g opacity='.6'><rect x='10' y='10' width='60' height='60' fill='red'/><circle cx='60' cy='60' r='30' fill='blue'/></g>"
            + "<ellipse cx='30' cy='70' rx='25' ry='15' fill='lime' fill-opacity='.3'/>",
        // Clips in groups that are turned and slanted, one within another, and one turned itself. The transforms are on groups
        // of their own: with both on one element the system leaves the clip where it was, and SVG has it move.
        "<defs><clipPath id='a'><rect x='20' y='15' width='50' height='60'/></clipPath>"
            + "<clipPath id='b'><path transform='rotate(30 50 50)' d='M30 30h45v40h-45z'/></clipPath></defs>"
            + "<g transform='rotate(20 50 50)'><g clip-path='url(#a)'><circle cx='50' cy='50' r='45' fill='teal'/>"
            + "<g transform='matrix(1 .2 .4 1 -10 -5)'><g clip-path='url(#b)'><rect width='100' height='100' fill='red'/></g></g></g></g>",
        "<defs><linearGradient id='a' x1='.1' y1='20%' x2='.9' y2='.7' gradientTransform='rotate(20 .5 .5)'><stop offset='.1' stop-color='red'/>"
            + "<stop offset='.4' stop-color='#fa0'/><stop offset='90%' stop-color='navy'/></linearGradient></defs>"
            + "<polygon fill='url(#a)' points='5 5 95 20 80 90 15 75'/>",
        "<defs><radialGradient id='a' cx='40' cy='45' r='50' gradientUnits='userSpaceOnUse' gradientTransform='matrix(1 .2 -.3 .8 9 5)'><stop stop-color='yellow'/>"
            + "<stop offset='.5' stop-color='teal'/><stop offset='1' stop-color='#102'/></radialGradient></defs>"
            + "<g transform='rotate(15 50 50)'><ellipse cx='50' cy='50' rx='45' ry='30' fill='url(#a)'/></g>",
        "<g transform='matrix(1 .3 .4 .8 -5 0)'><rect x='20' y='20' width='50' height='45' fill='teal' stroke='navy' stroke-width='9'/></g>",
    ])
    func aDrawingIsTheSystemsOwn(rule: String, body: String) throws {
        let file = TestLogo.file(body, root: "fill-rule='\(rule)'")
        let image = try #require(Self.image(file)), system = try #require(NSImage(data: file))
        let box = CGRect(x: 0, y: 0, width: 120, height: 120)
        let drawn = try Self.pixels(allColors: true) { $0.draw(image, in: box) }
        let expected = try Self.pixels(allColors: true) { context in
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            system.draw(in: box)
            NSGraphicsContext.restoreGraphicsState()
        }
        let largest = zip(drawn, expected).map { abs(Int($0) - Int($1)) }.max() ?? 255
        #expect(largest <= 64, "\(largest)")
        #expect(expected.contains { $0 < 0x80 }, "The system drew nothing")
    }

    /// Faded shapes in faded groups, against the system's transparency layers. Its SVG renderer fades such a shape twice,
    /// so it can't be the measure here.
    @Test func fadedGroupsAreTheSystemsLayers() throws {
        let body = "<g opacity='.7'><rect x='10' y='10' width='60' height='60' fill='red'/>"
            + "<circle cx='60' cy='60' r='30' fill='blue' opacity='.5'/>"
            + "<g opacity='.6'><ellipse cx='40' cy='70' rx='35' ry='15' fill='lime' fill-opacity='.8'/>"
            + "<rect x='30' y='30' width='30' height='60'/></g></g>"
        let image = try #require(Self.image(TestLogo.file(body)))
        let drawn = try Self.pixels(allColors: true) { $0.draw(image, in: CGRect(x: 0, y: 0, width: 120, height: 120)) }
        let expected = try Self.pixels(allColors: true) { context in
            func layer(_ opacity: CGFloat, _ draw: () -> Void) {
                context.saveGState()
                context.setAlpha(opacity)
                context.beginTransparencyLayer(auxiliaryInfo: nil)
                draw()
                context.endTransparencyLayer()
                context.restoreGState()
            }
            func fill(_ red: CGFloat, _ green: CGFloat, _ blue: CGFloat, _ opacity: CGFloat) {
                context.setFillColor(CGColor(srgbRed: red, green: green, blue: blue, alpha: opacity))
            }
            context.translateBy(x: 0, y: 120)
            context.scaleBy(x: 1.2, y: -1.2)
            layer(0.7) {
                fill(1, 0, 0, 1)
                context.fill(CGRect(x: 10, y: 10, width: 60, height: 60))
                fill(0, 0, 1, 0.5)
                context.fillEllipse(in: CGRect(x: 30, y: 30, width: 60, height: 60))
                layer(0.6) {
                    fill(0, 1, 0, 0.8)
                    context.fillEllipse(in: CGRect(x: 5, y: 55, width: 70, height: 30))
                    fill(0, 0, 0, 1)
                    context.fill(CGRect(x: 30, y: 30, width: 30, height: 60))
                }
            }
        }
        let differences = zip(drawn, expected).map { abs(Int($0) - Int($1)) }
        #expect(differences.max() ?? 255 <= 64)
        // Only at the edges. Elsewhere the two round differently at most.
        #expect(differences.filter { $0 > 2 }.count < 120 * 120 * 3 / 20)
    }

    /// How far each pixel of the reader's drawing of `d` is from the system's own smoothed fill of `path`, the same
    /// shape in a drawing of 100 by 100 units.
    private static func differences(_ d: String, _ path: CGPath, rule: String) throws -> [Int] {
        let image = try #require(image(TestLogo.file("<path fill-rule='\(rule)' d='\(d)'/>")))
        let drawn = try pixels { $0.draw(image, in: CGRect(x: 0, y: 0, width: 120, height: 120)) }
        let system = try pixels { context in
            context.translateBy(x: 0, y: 120)
            context.scaleBy(x: 1.2, y: -1.2)
            context.addPath(path)
            context.fillPath(using: rule == "evenodd" ? .evenOdd : .winding)
        }
        return zip(drawn, system).map { abs(Int($0) - Int($1)) }
    }

    /// What `draw` draws on white, 120 pixels a side: each pixel's red, or its red, green and blue if `allColors`.
    private static func pixels(allColors: Bool = false, _ draw: (CGContext) -> Void) throws -> [UInt8] {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(
            data: nil, width: 120, height: 120, bitsPerComponent: 8, bytesPerRow: 120 * 4,
            space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 120, height: 120))
        context.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1))
        draw(context)
        let bytes = UnsafeRawBufferPointer(start: try #require(context.data), count: 120 * 120 * 4)
        return bytes.indices.filter { allColors ? $0 % 4 != 3 : $0 % 4 == 0 }.map { bytes[$0] }
    }

    // MARK: Refused

    /// Each has a shape that would draw, so it is the construct that refuses the file.
    private static let refusedBodies: [String] = [
        // Elements
        "<script>alert(1)</script>", "<image href='https://logo.example/a.png'/>", "<use href='#a'/>",
        "<use xlink:href='https://logo.example/a.svg#a'/>", "<style>@import url(https://logo.example/a.css);</style>",
        "<foreignObject><p>a</p></foreignObject>", "<a href='https://logo.example/'><rect/></a>", "<text>a</text>",
        "<animate attributeName='x' to='9'/>", "<animateTransform/>", "<animateMotion/>", "<set attributeName='x' to='9'/>",
        "<line/>", "<polyline points='0,0 9,9'/>", "<svg/>", "<symbol/>", "<clipPath/>",
        "<mask/>", "<filter/>", "<pattern/>", "<linearGradient/>", "<radialGradient/>", "<metadata/>", "<switch/>",
        "<video/>", "<iframe/>", "<x:rect/>", "<svg:rect/>", "<Rect/>", "<title><rect/></title>", "<rect><rect/></rect>",
        "<path d=''><g/></path>",
        // Attributes
        "<rect onload='a()'/>", "<g onclick='a()'/>", "<g href='#a'/>", "<g xlink:href='https://logo.example/'/>",
        "<g style='fill:#fff'/>", "<g filter='a'/>",
        "<g clip-path='a'/>", "<g mask='a'/>", "<g xml:base='https://logo.example/'/>", "<g xmlns='http://www.w3.org/1999/xhtml'/>",
        "<g xmlns:a='http://www.w3.org/1999/xhtml'/>", "<rect rx='9'/>", "<path points='0,0'/>",
        "<title fill='#fff'>a</title>", "<defs fill='#fff'/>", "<g ID='a'/>",
        "<circle rx='9'/>", "<circle r='-1'/>", "<circle r='50%'/>", "<circle r='1e999'/>", "<circle r='1e5'/>", "<ellipse r='9'/>",
        "<ellipse rx='9'/>", "<ellipse ry='9'/>", "<ellipse rx='9' ry='-1'/>", "<ellipse rx='9' ry='auto'/>", "<circle><g/></circle>",
        "<g opacity=''/>", "<g opacity='50%'/>", "<g opacity='a'/>", "<g opacity='.5 .5'/>", "<g opacity='1e999'/>",
        "<g fill-opacity='inherit'/>", "<rect fill-opacity='.5a'/>", "<defs opacity='.5'/>", "<title opacity='.5'/>",
        // Transforms, among them some that can't be undone or that lose the numbers they are added to
        "<title transform='scale(2)'>a</title>", "<defs transform='scale(2)'/>", "<g transform='skewX(9)'/>", "<g transform='skewY(9)'/>",
        "<g transform='none'/>", "<g transform='Scale(2)'/>", "<g transform='scale'/>", "<g transform='scale()'/>", "<g transform='scale(2'/>",
        "<g transform='scale(2)a'/>", "<g transform='scale(2),'/>", "<g transform=',scale(2)'/>", "<g transform='scale(2),,scale(2)'/>",
        "<g transform='scale(2,)'/>", "<g transform='scale(,2)'/>", "<g transform='scale(1 2 3)'/>", "<g transform='translate(1px)'/>",
        "<g transform='translate(1 2 3)'/>", "<g transform='rotate(9 9)'/>", "<g transform='rotate(9deg)'/>", "<g transform='(2)'/>",
        "<g transform='matrix(1 0 0 1 0)'/>", "<g transform='matrix(1 0 0 1 0 0 0)'/>", "<g transform='url(#a)'/>",
        "<g transform='scale(0)'/>", "<g transform='scale(1 0)'/>", "<g transform='matrix(1 2 2 4 0 0)'/>",
        "<g transform='matrix(.1 .2 .3 .6 0 0)'/>", "<g transform='scale(1e999)'/>", "<g transform='scale(1e200)scale(1e200)'/>",
        "<g transform='scale(1e-200)scale(1e-200)'/>", "<g transform='scale(1e200)'><g transform='scale(1e200)'/></g>",
        "<g transform='translate(1e300)'/>", "<g transform='translate(1e20)translate(-1e20)'/>", "<g transform='rotate(9 1e20 0)'/>",
        "<g transform='matrix(1e200 0 0 1e200 1e200 0)'/>", "<g transform='scale(1e9)'><rect width='1' height='1'/></g>",
        // Large parts cancel, in what the origin is added up from and in the other four numbers.
        "<g transform='matrix(1 1 1 1.0000000001 0 0)translate(3e17 -3e17)translate(-3e17 3e17)'><rect width='9' height='9'/></g>",
        "<g transform='matrix(1 1 1 1.0000000001 0 0)matrix(10000000001 -1e10 -1e10 1e10 0 0)'><rect width='99' height='9'/></g>",
        String(repeating: "<g transform='scale(1e-20)'>", count: 29) + String(repeating: "</g>", count: 29),
        String(repeating: "<g transform='scale(1e20)'>", count: 29) + String(repeating: "</g>", count: 29),
        // References to paint, plain and escaped, in any attribute
        "<g fill='url(#a)'/>", "<g fill='url(https://logo.example/a.svg#a)'/>", "<g id='url(#a)'/>", "<g class='URL(#a)'/>",
        "<g id='&#x75;rl(#a)'/>", "<g id='url(\u{301}'/>", "<g caf\u{E9}='a'/>", "<caf\u{E9}/>",
        // Colours and rules
        "<g fill='Red'/>", "<g fill='grey'/>", "<g fill='orange'/>", "<g fill='transparent'/>", "<g fill='BLACK'/>", "<g fill='#ff'/>", "<g fill='#ffff'/>", "<g fill='#ffffffff'/>",
        "<g fill='#ggg'/>", "<g fill='#+12'/>", "<g fill='rgb(0,0)'/>", "<g fill='rgb(0,0,256)'/>", "<g fill='rgb(-1,0,0)'/>", "<g fill='rgb(0,0,.5)'/>",
        "<g fill='rgb(0%,0%,0%)'/>", "<g fill='rgb(0,0,0,0)'/>", "<g fill='rgb(0,0,0) a'/>", "<g fill='rgba(0,0,0,1)'/>", "<g fill='currentColor'/>", "<g fill='inherit'/>",
        "<g fill='rgb(200-0-0)'/>", "<g fill='rgb(200,30 40)'/>", "<g fill='rgb(200 30 40)'/>", "<g fill='rgb(0,,0,0)'/>", "<g fill='rgb(,0,0,0)'/>",
        "<g fill='rgb(0,0,0,)'/>", "<g fill='rgb(0,0,0'/>", "<g fill='rgb(+1,0,0)'/>", "<g fill='rgb(1e1,0,0)'/>", "<g fill='rgb(1.0,0,0)'/>",
        "<g fill=''/>", "<g fill='#fff '/>", "<g fill='#\u{FF11}\u{FF11}\u{FF11}'/>", "<g fill-rule='inherit'/>",
        // Path commands and numbers
        "<path d='S9 9 9 0'/>", "<path d='T9 9'/>", "<path d='A9 9 0 0 1 9 9'/>", "<path d='M0 0S9 9 9'/>", "<path d='M0 0T9'/>",
        "<path d='M0 0A9 9 0 0 1 9'/>", "<path d='M0 0A9 9 0 2 1 9 9'/>", "<path d='M0 0A9 9 0 0 .5 9 9'/>",
        "<path d='M0 0A9 9 0 -1 1 9 9'/>", "<path d='M0 0A9 9 0 0 1'/>", "<path d='M0 0A1e999 9 0 0 1 9 9'/>",
        "<path d='M0 0A1e9 1e9 0 1 1 9 9'/>", "<path d='M0 0Q-9000 0 2000 0T0 0'/>", "<path d='M0 0R9 9'/>", "<path d='M0 0B9'/>", "<path d='L9 9'/>",
        "<path d='z'/>", "<path d='9 9'/>", "<path d='M0'/>", "<path d='M0 0L9'/>", "<path d='M0 0C1 2 3 4 5'/>",
        "<path d='M0 0L'/>", "<path d='M0 0L,9 9'/>", "<path d='M0 0L9,,9'/>", "<path d='M0 0L9 9,'/>", "<path d='M0 0z9'/>",
        "<path d='M0 0L9 9 url(#a)'/>", "<path d='none'/>", "<path d='M0 0Lnan 9'/>", "<path d='M0 0Linf 9'/>",
        "<path d='M0 0L1e999 9'/>", "<path d='M0 0L-1e999 9'/>", "<path d='M0 0l9e307 0 9e307 0 9e307 0'/>",
        "<path d='M0 0L\u{0661} 9'/>", "<path d='M0 0L0x1 9'/>", "<path d='M0 0L1e6 9'/>",
        "<path d='M0 0L\(String(repeating: "1", count: 41)) 9'/>", "<polygon points='0,0 9'/>", "<polygon points='0,0 9,9,'/>",
        "<polygon points='0,0 9,1e999'/>", "<rect width='-1'/>", "<rect width='1e999'/>", "<rect width='50%'/>",
        "<rect width='auto'/>", "<rect x=''/>", "<rect x='1e308' width='1e308'/>",
        // XML
        "&a;", "<title>&a;</title>", "<g id='&a;'/>", "<title>&nbsp;</title>", "<?a b?>", "<?xml version='1.0'?>",
        "<![CDATA[a]]>", "<!DOCTYPE svg>", "<!ENTITY a 'b'>", "<!-- <?a?> -->", "<g>", "</g>", "<g id=a/>", "<g id='a' id='b'/>",
        "\u{0}", "\u{8}",
    ]

    @Test(arguments: refusedBodies)
    func anythingElseRefusesTheFile(body: String) {
        #expect(CompanyLogoFile(TestLogo.file(Self.shape + body)) == nil)
        #expect(CompanyLogoFile(TestLogo.file("<defs>" + body + "</defs>" + Self.shape)) == nil, "In defs")
    }

    @Test func anUnusableRootRefusesTheFile() {
        for viewBox in [nil, "", "0 0 100", "0 0 100 100 100", "0 0 0 100", "0 0 100 0", "0 0 -100 100", "0 0 1e999 100",
                        "nan 0 100 100", "0 0 100% 100", "0 0 1e-320 1e-320", "1e300 0 1e-300 1e-300", "a"] as [String?] {
            #expect(CompanyLogoFile(TestLogo.file("", viewBox: viewBox)) == nil, "\(viewBox ?? "none")")
        }
        for root in ["width='1e999'", "height='nan'", "width='auto'", "x='url(#a)'", "onload='a()'", "style='a'", "version='\u{E9}'",
                     "preserveAspectRatio='none'", "viewBox='0 0 9 9'", "xmlns:xlink='https://logo.example/'",
                     "a:b='c' xmlns:a='https://logo.example/'", "href='https://logo.example/'",
                     "transform='scale(2)'", "opacity='a'", "stroke-linejoin='a'"] {
            #expect(CompanyLogoFile(TestLogo.file(Self.shape, root: root)) == nil, "\(root)")
        }
        let namespace = "xmlns='http://www.w3.org/2000/svg'"
        for file in ["", " ", "a", "{}", "<html><body/></html>", "<g \(namespace) viewBox='0 0 9 9'>\(Self.shape)</g>",
                     "<svg viewBox='0 0 9 9'>\(Self.shape)</svg>",
                     "<svg xmlns='http://www.w3.org/1999/xhtml' viewBox='0 0 9 9'>\(Self.shape)</svg>",
                     "<s:svg xmlns:s='http://www.w3.org/2000/svg' viewBox='0 0 9 9'/>"] {
            #expect(CompanyLogoFile(Data(file.utf8)) == nil, "\(file)")
        }
        let whole = TestLogo.square
        #expect(CompanyLogoFile(whole.dropLast(3)) == nil, "Cut off")
        #expect(CompanyLogoFile(whole + whole) == nil, "Two roots")
        #expect(CompanyLogoFile(whole + Data("a".utf8)) == nil, "Text after the root")
    }

    /// Every way to declare an entity or to name another file or encoding, before the root.
    @Test(arguments: [
        "<!DOCTYPE svg>", "<!DOCTYPE svg SYSTEM 'https://logo.example/a.dtd'>",
        "<!DOCTYPE svg PUBLIC '-//W3C//DTD SVG 1.1//EN' 'http://www.w3.org/Graphics/SVG/1.1/DTD/svg11.dtd'>",
        "<!DOCTYPE svg [<!ENTITY a 'b'>]>", "<!DOCTYPE svg [<!ENTITY a SYSTEM 'https://logo.example/a'>]>",
        "<!DOCTYPE svg [<!ENTITY % a SYSTEM 'https://logo.example/a.dtd'> %a;]>", "<!doctype svg>", "<!ENTITY a 'b'>",
        "<?xml-stylesheet href='https://logo.example/a.css'?>", "<?xml version='1.0'?><?a?>", " <?xml version='1.0'?>",
        "<?xml version='1.0'?><?xml version='1.0'?>", "<?xml version='1.1'?>", "<?xml encoding='UTF-8'?>", "<?xml",
        "<?xml version='1.0' encoding='UTF-16'?>", "<?xml version='1.0' encoding='x-made-up'?>", "<?xml version='1.0' encoding=''?>",
        "<?xml version='1.0' encoding='ISO-8859-15'?>", "<?xml version='1.0' encoding='ISO-8859-1 '?>", "<?xml version='1.0' encoding='latin1'?>",
        "<?xml version='1.0' encoding='UTF-7'?>", "<?xml version='1.0' a='b'?>",
    ])
    func aPrologThatIsNotPlainRefusesTheFile(prolog: String) {
        #expect(CompanyLogoFile(Data(prolog.utf8) + TestLogo.square) == nil)
    }

    @Test func anEncodingOtherThanUTF8RefusesTheFile() throws {
        let text = String(decoding: TestLogo.square, as: UTF8.self)
        for encoding in [String.Encoding.utf16, .utf16LittleEndian, .utf16BigEndian, .utf32] {
            #expect(CompanyLogoFile(try #require(text.data(using: encoding))) == nil, "\(encoding)")
        }
        let latin = TestLogo.file(Self.shape + "<title>caf\u{E9}</title>")
        #expect(CompanyLogoFile(latin) != nil)
        #expect(CompanyLogoFile(try #require(String(decoding: latin, as: UTF8.self).data(using: .isoLatin1))) == nil)
    }

    /// Those two name the same characters as UTF-8 for bytes below 0x80, so such a file can only mean one thing. With any
    /// other byte in it, it can't be told what it means.
    @Test(arguments: ["iso-8859-1", "ISO-8859-1", "us-ascii", "US-ASCII"])
    func anotherEncodingIsTakenOnlyForAFileInASCII(encoding: String) throws {
        let start = "<?xml version=\"1.0\" encoding=\"\(encoding)\"?>\n"
        let image = try #require(Self.image(Data(start.utf8) + TestLogo.file("<title>cafe</title>" + Self.shape)))
        #expect(try Self.color(image, 60, 60) == "000000")
        #expect(CompanyLogoFile(Data(start.utf8) + TestLogo.file("<title>caf\u{E9}</title>" + Self.shape)) == nil, "In UTF-8")
        #expect(CompanyLogoFile(Data((start + "<!--\u{E9}-->").utf8) + TestLogo.square) == nil, "In a comment")
        #expect(CompanyLogoFile(Data(("\u{FEFF}" + start).utf8) + TestLogo.square) == nil, "A byte order mark")
        var latin = Data(start.utf8) + TestLogo.file("<title>cafe</title>" + Self.shape)
        latin[try #require(latin.range(of: Data("cafe".utf8))).upperBound - 1] = 0xE9
        #expect(CompanyLogoFile(latin) == nil, "In ISO-8859-1")
    }

    /// A file of entities within entities, which would unpack to gigabytes, is refused before any is.
    @Test func nestedEntitiesAreNeverUnpacked() {
        var entities = "<!ENTITY a0 'aaaaaaaaaa'>"
        for level in 1...10 {
            entities += "<!ENTITY a\(level) '\(String(repeating: "&a\(level - 1);", count: 10))'>"
        }
        let file = Data("<!DOCTYPE svg [\(entities)]>".utf8) + TestLogo.file("<title>&a10;</title>" + Self.shape)
        let start = Duration.onThisThread
        #expect(CompanyLogoFile(file) == nil)
        #expect(.onThisThread - start < .seconds(1))
    }

    /// Nothing to see on the avatar's white circle.
    @Test func aBlankDrawingIsNoLogo() {
        for body in ["", "<rect width='100' height='100' fill='white'/>", "<rect width='100' height='100' fill='none'/>",
                     "<rect x='200' width='100' height='100'/>", "<defs>\(Self.shape)</defs>", "<path d=''/>", "<rect/>"] {
            #expect(Self.image(TestLogo.file(body)) == nil, "\(body)")
        }
    }

    // MARK: Bounds

    @Test func theBytesAreBounded() {
        func file(_ count: Int) -> Data {
            TestLogo.square.dropLast(6) + Data(repeating: UInt8(ascii: " "), count: count - TestLogo.square.count) + Data("</svg>".utf8)
        }
        #expect(Self.read(file(CompanyLogoFile.byteLimit)) != nil)
        #expect(Self.read(file(CompanyLogoFile.byteLimit + 1)) == nil)
    }

    @Test func theElementsAndTheirDepthAreBounded() {
        // The root is one of them.
        let elements = CompanyLogoFile.elementLimit - 1, depth = CompanyLogoFile.depthLimit - 2
        #expect(Self.image(TestLogo.file(String(repeating: "<rect width='100' height='1'/>", count: elements))) != nil)
        #expect(Self.read(TestLogo.file(String(repeating: "<g/>", count: elements + 1))) == nil)
        func nested(_ depth: Int) -> Data {
            TestLogo.file(String(repeating: "<g>", count: depth) + Self.shape + String(repeating: "</g>", count: depth))
        }
        #expect(Self.read(nested(depth)) != nil)
        #expect(Self.read(nested(depth + 1)) == nil)
        #expect(Self.read(TestLogo.file(String(repeating: "<g>", count: 40_000))) == nil)
    }

    /// Counted over the whole file, polygons and closes too.
    @Test func theNumbersAreBounded() {
        let half = CompanyLogoFile.numberLimit / 2
        let polygon = "<polygon points='" + String(repeating: "9 ", count: half) + "'/>"
        func path(_ closes: Int) -> String { "<path d='M9 9" + String(repeating: "z", count: closes) + "'/>" }
        #expect(Self.read(TestLogo.file(polygon + path(half - 2))) != nil)
        #expect(Self.read(TestLogo.file(polygon + path(half - 1))) == nil)
        #expect(Self.read(TestLogo.file(polygon + polygon + "<path d='M9 9'/>")) == nil)
    }

    /// Reading a number of 100,000 digits is slow.
    @Test func theLengthOfANumberIsBounded() {
        func file(_ length: Int) -> Data { TestLogo.file("<path d='M" + String(repeating: "0", count: length - 1) + "9 9'/>") }
        #expect(Self.read(file(40)) != nil)
        #expect(Self.read(file(41)) == nil)
    }

    /// Counted over the whole file, whatever is drawn with them: a curve that needs one number pair, or a circle.
    @Test func theLinesAreBounded() {
        let curves = CompanyLogoFile.lineLimit / 128
        let circle = "<circle cx='50' cy='-2350' r='2400'/>"
        #expect(Self.read(TestLogo.file(Self.farCurves(curves - 2))) != nil)
        #expect(Self.read(TestLogo.file(Self.farCurves(curves + 1))) == nil)
        #expect(Self.read(TestLogo.file(Self.farCurves(curves - 2) + circle)) == nil)
        #expect(Self.read(TestLogo.file(String(repeating: circle, count: CompanyLogoFile.elementLimit - 1))) == nil)
    }

    /// A path of `count` curves, each two numbers and drawn as the most lines one may be.
    private static func farCurves(_ count: Int) -> String {
        "<path fill-rule='evenodd' d='M0 0Q9900 50 0 100T" + (0..<count - 1).map { "0 \([0, 100, 100, 0][$0 % 4])" }.joined(separator: " ") + "'/>"
    }

    /// As many numbers of `Q` as a file may have. Each curve is drawn as the most lines one may be, nearly all of them in the
    /// drawing's rows.
    private static func farQuads() -> String {
        var random = SeededRandom()
        func at() -> String { String(format: "%.3f", Double.random(in: 0...100, using: &random)) }
        return "<path fill-rule='evenodd' d='M0 0Q" + (0..<(CompanyLogoFile.numberLimit - 2) / 4)
            .map { "9900 \(at()) \(at()) \($0.isMultiple(of: 2) ? 100 : 0)" }.joined(separator: " ") + "'/>"
    }

    /// Does `act` at the check of the limit numbered `check`.
    private static func atCheck(_ check: Int, _ act: @escaping @Sendable () -> Void) -> @Sendable () -> Bool {
        let count = Mutex(0)
        return {
            let number = count.withLock { count in
                count += 1
                return count
            }
            if number == check { act() }
            return false
        }
    }

    /// The square is checked once as it is read, for each of its two elements, then once for each row of the drawing and
    /// at its end.
    private static let readingAndDrawing = [2, 100]

    /// The thread is held for longer than the limit part way, as the app's suspension or a busy phone holds it.
    @Test(arguments: readingAndDrawing)
    func aReadThatIsHeldStillGivesTheLogo(check: Int) {
        let wasHeld = Mutex(false)
        let hold = Self.atCheck(check) {
            Thread.sleep(forTimeInterval: 0.6)
            wasHeld.withLock { $0 = true }
        }
        CompanyLogoFile.$onCheck.withValue(hold) {
            #expect(CompanyLogoFile(TestLogo.square, timeLimit: .milliseconds(500))?.image() != nil)
        }
        #expect(wasHeld.withLock { $0 })
    }

    /// The same, but the thread works all the while.
    @Test(arguments: readingAndDrawing)
    func aFileOverTheLimitIsRefused(check: Int) {
        let work = Self.atCheck(check) {
            let end = Duration.onThisThread + .milliseconds(500)
            while .onThisThread < end {}
        }
        CompanyLogoFile.$onCheck.withValue(work) {
            #expect(CompanyLogoFile(TestLogo.square, timeLimit: .milliseconds(500))?.image() == nil)
        }
        #expect(CompanyLogoFile(TestLogo.square, timeLimit: .zero) == nil)
    }

    /// What a read and its drawing do, by counts that are the same on every run and every machine.
    private final class Meter: Sendable {
        /// `most` is the most work between two checks, `late` the work after the check that ended the limit.
        /// `longest` is the most processor time from one check to the next, the time before the first and after the last too.
        struct Count {
            var checks = 0, work = 0, sinceCheck = 0, most = 0, late = 0, isOver = false
            var checked = Duration.zero, longest = Duration.zero
        }
        private let state = Mutex(Count())
        private let lastCheck: Int, workLimit: Int

        /// Ends the time limit at the check numbered `lastCheck`, or the first one after `workLimit`.
        init(lastCheck: Int = .max, workLimit: Int = .max) { (self.lastCheck, self.workLimit) = (lastCheck, workLimit) }

        var count: Count { state.withLock { $0 } }

        func measure<Result>(_ act: () -> Result) -> Result {
            state.withLock { $0.checked = .onThisThread }
            defer { state.withLock { $0.longest = max($0.longest, .onThisThread - $0.checked) } }
            return CompanyLogoFile.$onCheck.withValue({ self.check() }, operation: {
                CompanyLogoFile.$onWork.withValue({ self.add($0) }, operation: act)
            })
        }

        private func check() -> Bool {
            state.withLock {
                $0.checks += 1
                $0.sinceCheck = 0
                $0.longest = max($0.longest, .onThisThread - $0.checked)
                $0.checked = .onThisThread
                if $0.checks >= lastCheck || $0.work >= workLimit { $0.isOver = true }
                return $0.isOver
            }
        }

        private func add(_ work: Int) {
            state.withLock {
                $0.work += work
                $0.sinceCheck += work
                $0.most = max($0.most, $0.sinceCheck)
                if $0.isOver { $0.late += work }
            }
        }
    }

    /// One of each thing the limit is checked at: 15 elements, 4 transforms, 11 commands and 3 points, and the uses of a clip and a
    /// gradient.
    private static let checked = TestLogo.file(
        "<g opacity='.5' transform='translate(1) scale(1) rotate(0)'>" + shape
            + "<path d='M0 0H90V90L0 90 5 80Q9 9 9 0T9 9C1 1 2 2 9 0S2 2 9 0A5 5 0 0 1 0 0z'/></g>"
            + "<polygon points='0 0 9 0 9 9'/><circle r='9'/><ellipse rx='9' ry='5'/><title>a</title>"
            + "<defs><clipPath id='a'>" + shape + "</clipPath></defs><g clip-path='url(#a)'/>"
            + "<linearGradient id='b' gradientTransform='scale(1)'><stop/></linearGradient><rect width='9' height='9' stroke='red' fill='url(#b)'/>")

    private static let readingChecks = 15 + 4 + 11 + 3 + 1 + 1
    /// One before each row of the canvas, 4 for each of the drawing's, and one at the end.
    private static let drawingChecks = CompanyLogoFile.side * 4 + 1

    /// Fails if a check is taken out, or made less often.
    @Test func theLimitIsCheckedAtEveryStep() {
        let reading = Meter(), read = reading.measure { Self.read(Self.checked) }
        #expect(reading.count.checks == Self.readingChecks)
        let drawing = Meter(), image = drawing.measure { read?.image() }
        #expect(image != nil && drawing.count.checks == Self.drawingChecks)
    }

    /// Whichever check the limit ends at, the reader does nothing after it.
    @Test func nothingIsDoneOnceTheLimitIsOver() {
        let reading = Self.readingChecks, drawing = Self.drawingChecks
        for check in Array(1...reading) + [1, 2, drawing / 2, drawing - 1, drawing].map({ reading + $0 }) {
            let meter = Meter(lastCheck: check)
            #expect(meter.measure { Self.read(Self.checked)?.image() } == nil, "Check \(check)")
            #expect(meter.count.checks == check && meter.count.late == 0, "Check \(check)")
        }
    }

    /// Files at the bounds, among them the costliest found.
    @Test func theCostliestFilesDoLittleBetweenTwoChecks() throws {
        var random = SeededRandom()
        func at(_ range: ClosedRange<Double> = 0...100) -> String {
            String(format: "%.3f", Double.random(in: range, using: &random))
        }
        let limit = CompanyLogoFile.numberLimit - 2
        func path(_ start: String, _ count: Int, _ next: (Bool) -> String) -> String {
            "<path fill-rule='evenodd' d='\(start)" + (0..<count).map { next($0.isMultiple(of: 2)) }.joined(separator: " ") + "'/>"
        }
        let rect = "<rect width='100' height='100'/>"
        let far = Self.farQuads()
        // Slow to compare or hash, as the reader once did: for up to 5 seconds in a fill, and 2 in names.
        func marks(_ count: Int) -> String {
            "\u{345}\u{35D}\u{35C}\u{315}\u{301}\u{316}\u{321}\u{334}".unicodeScalars.map { String(repeating: String($0), count: count) }.joined()
        }
        let files = [
            ("marks in a fill", "<g fill='\(marks(8_000))'/>"), ("marks in an id", "<g id='\(marks(8_000))'/>" + rect),
            ("marks in names", "<g a\(marks(3_100))='' b\(marks(3_100))='' c\(marks(1_600))=''/>"),
            // Nearly level, on top of each other, and across the middle of a row, which a line has to cross to be filled.
            ("flat quads", path("M0 50.1Q", limit / 4) { _ in "200 \(at(50.08...50.13)) 0 \(at(50.08...50.13))" }),
            ("flat quads, near", path("M0 50.1Q", limit / 4) { _ in "100 \(at(50.08...50.13)) 0 \(at(50.08...50.13))" }),
            ("steep quads", path("M0 0Q", limit / 4) { _ in "\(at(200...201)) \(at(200...201)) \(at(0...1)) \(at(0...1))" }),
            ("wide quads", path("M0 0Q", limit / 4) { "\(at()) \(at()) \($0 ? 100 : 0) \(at())" }),
            ("cubics", path("M0 0C", limit / 6) { "\(at()) \($0 ? 333 : -233) \(at()) \($0 ? -233 : 333) \(at()) \($0 ? 100 : 0)" }),
            ("uprights", path("M50 0", limit) { $0 ? "V100" : "V0" }),
            ("rects", String(repeating: rect, count: CompanyLogoFile.elementLimit - 1)),
            ("tall quads", path("M0 0Q", limit / 4) { "\(at()) \(at()) \(at()) \($0 ? 100 : 0)" }),
            ("quads with a far control point", far),
            ("the same under rects", far + String(repeating: rect, count: CompanyLogoFile.elementLimit - 2)),
            // Its curves cross each other, which the system's own fill takes seconds over (decision 0135).
            ("tall quads, drawn whole", path("M0 0Q", 1_000) { "\(at()) \(at()) \(at()) \($0 ? 100 : 0)" }),
        ]
        try Self.expectLittleBetweenChecks(files, named: "company-logo-costs.txt")
    }

    /// The same for arcs, circles, transforms and opacity.
    @Test func theCostliestFadedAndTurnedFilesDoLittleBetweenTwoChecks() throws {
        func times(_ count: Int, _ text: String) -> String { String(repeating: text, count: count) }
        let faint = "<rect width='100' height='100' opacity='.01'/>", marks = times(16_000, "\u{345}\u{35D}\u{35C}\u{315}")
        // As many groups open at once as there may be, each with a shape beside the next so that it needs its own layer.
        let layers = times(33, times(29, "<g opacity='.9'>" + faint) + faint + times(29, "</g>"))
        // The lines left beside `layers`, which has 990 rectangles of 4 lines.
        let left = CompanyLogoFile.lineLimit - 990 * 4
        let files = [
            // The costliest found (decision 0156).
            ("quads with a far control point under layers", Self.farQuads() + layers),
            ("layers", layers), ("the most lines under layers", Self.farCurves(left / 128 - 1) + layers),
            ("the most lines under faint shapes", Self.farCurves(left / 128 - 33) + times(1_990, faint)),
            ("faint circles", times(1_999, "<circle cx='50' cy='50' r='70' opacity='.01'/>")),
            // Each almost a whole ellipse, as high as the drawing and far wider.
            ("arcs", "<path d='M50 0a" + times(left / 512 - 1, "2400 50 0 1 0 .1 0 ") + "'/>" + layers),
            ("transforms", "<g transform='" + times(14_000, "rotate(1)") + "'/>" + faint),
            ("marks in a transform", "<g transform='\(marks)'/>"), ("marks in an opacity", "<g opacity='\(marks)'/>"),
        ]
        try Self.expectLittleBetweenChecks(files, named: "company-logo-costs-faded.txt")
    }

    /// The same for clips and attributes that are ignored.
    @Test func theCostliestClippedFilesDoLittleBetweenTwoChecks() throws {
        func times(_ count: Int, _ text: String) -> String { String(repeating: text, count: count) }
        let shape = Self.shape
        let clip = "<clipPath id='a'><rect width='100' height='100'/></clipPath>"
        let faint = "<rect width='100' height='100' opacity='.01' clip-path='url(#a)'/>"
        let nested = times(29, "<g opacity='.9' clip-path='url(#a)'>" + faint) + faint + times(29, "</g>")
        let marks = times(3_800, "\u{345}\u{35D}\u{35C}\u{315}\u{301}\u{316}\u{321}\u{334}"), id = times(30_000, "a")
        let files = [
            ("a clip on each shape", clip + times(1_700, faint)), ("clips in clips under layers", clip + times(33, nested)),
            ("the most lines under clips", clip + Self.farCurves(CompanyLogoFile.lineLimit / 128 - 130) + times(33, nested)),
            ("turned clips", clip + times(990, "<g transform='rotate(1)' clip-path='url(#a)'>\(shape)</g>")),
            ("clips on nothing", clip + times(1_990, "<g clip-path='url(#a)'/>")),
            ("a long name", clip.replacing("'a'", with: "'\(id)'") + "<g clip-path='url(#\(id))'>\(shape)</g>"),
            ("data attributes", "<g " + (0..<9_000).map { "data-\($0)=''" }.joined(separator: " ") + ">\(shape)</g>"),
            ("marks in a data attribute", "<g data-a='\(marks)'>\(shape)</g>"), ("marks in a clip-path", "<g clip-path='url(#\(marks))'/>"),
            ("marks in names of clips", "<clipPath id='\(marks)'>\(shape)</clipPath>\(shape)"),
        ]
        try Self.expectLittleBetweenChecks(files, named: "company-logo-costs-clipped.txt")
    }

    /// The same for gradients and strokes. What each adds to a row is taken from the lines a file has left.
    @Test func theCostliestGradientsAndStrokesDoLittleBetweenTwoChecks() throws {
        func times(_ count: Int, _ text: String) -> String { String(repeating: text, count: count) }
        let faint = "<rect width='100' height='100' opacity='.01'/>", most = CompanyLogoFile.lineLimit / (CompanyLogoFile.gradientLines + 4)
        let layers = times(28, times(29, "<g opacity='.9'>" + faint) + faint + times(29, "</g>"))
        // So short that each pixel is somewhere else among the stops.
        let stops = (1...CompanyLogoFile.stopLimit).map { "<stop offset='\($0)e-3' stop-opacity='.5'/>" }.joined()
        let linear = "<linearGradient id='a' x2='.013' y2='.007' spreadMethod='repeat'>\(stops)</linearGradient>"
        let radial = "<radialGradient id='a' r='.013' fx='.505' spreadMethod='reflect'>\(stops)</radialGradient>"
        let stroked = "<rect x='1' y='1' width='98' height='98' opacity='.5' stroke='red'/>"
        let marks = times(16_000, "\u{345}\u{35D}\u{35C}\u{315}")
        let files = [
            ("linear gradients", linear + times(most, Self.filled)), ("radial gradients", radial + times(most, Self.filled)),
            ("radial gradients in layers", radial + times(29, "<g opacity='.9'>" + Self.filled) + Self.filled + times(29, "</g>") + layers),
            ("radial gradients on many lines", radial + times(most / 2, Self.filled) + Self.farCurves((CompanyLogoFile.lineLimit / 2 - 4_000) / 128) + layers),
            ("a gradient in the box around the most lines", linear + Self.farCurves(CompanyLogoFile.lineLimit / 128 - 70).replacing("<path", with: "<path fill='url(#a)'")),
            ("gradients that take another's stops", (0..<1_700).map { "<linearGradient id='g\($0)' href='#a'/>" }.joined() + linear
                + (0..<most).map { "<rect width='100' height='100' fill='url(#g\($0))'/>" }.joined()),
            ("a gradient's transforms", "<linearGradient id='a' gradientTransform='" + times(12_000, "rotate(1)") + "'><stop/></linearGradient>" + times(most, Self.filled)),
            ("a long name", "<linearGradient id='\(times(60_000, "a"))'><stop/></linearGradient><g fill='url(#\(times(60_000, "a")))'>" + times(most, Self.shape) + "</g>"),
            ("strokes in layers", times((CompanyLogoFile.lineLimit - 4_000) / (CompanyLogoFile.strokeLines + 14), stroked) + layers),
            ("strokes in layers in layers", times(4, times(29, "<g opacity='.9'>" + stroked) + stroked + times(29, "</g>")) + layers),
            ("marks in a stroke", "<g stroke='\(marks)'/>"), ("marks in a dash", "<g stroke-dasharray='\(marks)'/>"),
            ("marks in a stop", "<linearGradient><stop stop-color='\(marks)'/></linearGradient>"),
            ("marks in a gradient's name", "<linearGradient id='\(marks)'><stop/></linearGradient>" + Self.shape),
        ]
        try Self.expectLittleBetweenChecks(files, named: "company-logo-costs-painted.txt")
    }

    /// The time a plain loop takes to put `count` pixels on others, as the end of a layer does: the slowest work counted.
    private static func timeToBlend(_ count: Int) -> Duration {
        let above = [SIMD4<Float>](repeating: .one, count: CompanyLogoFile.side * 4)
        var below = above
        let start = Duration.onThisThread
        for index in 0..<count {
            let pixel = above[index % above.count] * 0.5
            below[index % above.count] = pixel + below[index % above.count] * (1 - pixel.w)
        }
        return .onThisThread - start
    }

    /// Reads each file, and draws the rows of it that hold its first few million steps: the lines are the same in each row.
    private static func expectLittleBetweenChecks(_ files: [(String, String)], named attachment: String) throws {
        // An arc is drawn as the most lines a command may be: 128 for each quarter turn. A shape before it may be closed.
        let readingLimit = 4 * 128 + 2
        // A row looks at each line once. It writes its 480 pixels once as it begins, once for each shape, and twice for each
        // layer: as it opens, and as it is put on the one below.
        let rowLimit = CompanyLogoFile.lineLimit + (1 + 2 * CompanyLogoFile.elementLimit) * CompanyLogoFile.side * 4
        var costs: [String] = [], steps: [(name: String, read: Duration, reading: Meter.Count, drawing: Meter.Count)] = []
        let before = timeToBlend(rowLimit)
        for (name, body) in files {
            let file = TestLogo.file(body)
            #expect(file.count <= CompanyLogoFile.byteLimit)
            let start = Duration.onThisThread
            let reading = Meter(), read = reading.measure { Self.read(file) }
            let readTime = Duration.onThisThread - start
            let drawing = Meter(workLimit: name.hasSuffix("drawn whole") ? .max : 3_000_000)
            _ = drawing.measure { read?.image() }
            let time = Duration.onThisThread - start
            steps.append((name, readTime, reading.count, drawing.count))
            costs.append("\(name): \(time), reading \(reading.count), drawing \(drawing.count)")
            // All but the files of marks must get to the fill they are here for.
            #expect(name.hasPrefix("marks") || read != nil, "\(name) is refused")
            #expect(reading.count.most <= readingLimit, "\(name)")
            #expect(drawing.count.most <= rowLimit, "\(name)")
            // For what no count sees, such as slow compares of text. The slowest took 1.3 seconds at background priority on
            // a busy Mac, and of marks 0.12.
            #expect(time < .seconds(name.hasPrefix("marks") ? 2 : 20), "\(name)")
        }
        // For what the reader doesn't count, such as a fill by the system: no step takes ten times what the loop takes over
        // the most work a row may do, nor one of the drawing over the most this file's rows did.
        let blend = max(before, timeToBlend(rowLimit))
        costs.append("the loop: \(blend)")
        for (name, readTime, reading, drawing) in steps {
            // At least a twentieth, since the end of the drawing costs the same for every file.
            let share = Double(max(drawing.most, rowLimit / 20)) / Double(rowLimit)
            // Ten times the most seen: 0.12 of the loop's time for a step of the reading, and 0.36 for all of it.
            #expect(reading.longest < blend * 1.2, "\(name)")
            #expect(readTime < blend * 3.6, "\(name)")
            #expect(drawing.longest < blend * 10 * share, "\(name)")
        }
        Attachment.record(Data(costs.joined(separator: "\n").utf8), named: attachment)
    }
}

/// The same numbers on every run (SplitMix64).
struct SeededRandom: RandomNumberGenerator {
    private var state: UInt64 = 388

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var bits = state
        bits = (bits ^ (bits >> 30)) &* 0xBF58_476D_1CE4_E5B9
        bits = (bits ^ (bits >> 27)) &* 0x94D0_49BB_1331_11EB
        return bits ^ (bits >> 31)
    }
}

extension Duration {
    /// The processor time this thread has had, which a pause doesn't add to.
    static var onThisThread: Duration { .nanoseconds(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) }
}
