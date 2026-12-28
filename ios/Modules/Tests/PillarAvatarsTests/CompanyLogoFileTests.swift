import CoreGraphics
import Foundation
import Synchronization
import Testing
import UIKit
@testable import Pillar

/// Made-up logo files.
enum TestLogo {
    static let color = UIColor(red: 0, green: 0.8, blue: 0.2, alpha: 1)

    /// A file with `body` in a drawing of 100 by 100 units, `root` among the root's attributes.
    static func file(_ body: String, viewBox: String? = "0 0 100 100", root: String = "") -> Data {
        let box = viewBox.map { " viewBox=\"\($0)\"" } ?? ""
        return Data("<svg xmlns=\"http://www.w3.org/2000/svg\"\(box) \(root)>\(body)</svg>".utf8)
    }

    /// One colour all over.
    static let square = file("<rect width=\"100\" height=\"100\" fill=\"#00cc33\"/>")
}

/// What the logo reader takes, what it refuses, and what a hostile file can cost (decision 0135).
@Suite(.timeLimit(.minutes(1)))
struct CompanyLogoFileTests {
    private static let shape = "<rect width=\"100\" height=\"100\"/>"

    private static func image(_ file: Data) -> CGImage? { CompanyLogoFile(file)?.image() }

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

    /// The attributes real files have on their root, a byte order mark, and an XML declaration.
    @Test func theRootsUsualAttributesAreTaken() {
        let root = "xmlns:xlink='http://www.w3.org/1999/xlink' version='1.2' baseProfile='tiny-ps' id='a' class='b' "
            + "x='0px' y='0px' width='100%' height='24.5mm' xml:space='preserve' fill='#c00' fill-rule='evenodd'"
        let file = TestLogo.file(Self.shape, root: root)
        for start in ["", "\u{FEFF}", "<?xml version=\"1.0\"?>\n", "<?xml version='1.0' encoding='utf-8' standalone='no'?>\r\n",
                      "\u{FEFF}<?xml version=\"1.0\" encoding=\"UTF-8\"?><!-- Made by hand -->\n"] {
            #expect(Self.image(Data(start.utf8) + file) != nil, "\(start)")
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

    /// What `draw` draws in black on white, 120 pixels a side, as one shade of grey for each.
    private static func pixels(_ draw: (CGContext) -> Void) throws -> [UInt8] {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(
            data: nil, width: 120, height: 120, bitsPerComponent: 8, bytesPerRow: 120 * 4,
            space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 120, height: 120))
        context.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1))
        draw(context)
        let bytes = UnsafeRawBufferPointer(start: try #require(context.data), count: 120 * 120 * 4)
        return stride(from: 0, to: bytes.count, by: 4).map { bytes[$0] }
    }

    // MARK: Refused

    /// Each has a shape that would draw, so it is the construct that refuses the file.
    private static let refusedBodies: [String] = [
        // Elements
        "<script>alert(1)</script>", "<image href='https://logo.example/a.png'/>", "<use href='#a'/>",
        "<use xlink:href='https://logo.example/a.svg#a'/>", "<style>@import url(https://logo.example/a.css);</style>",
        "<foreignObject><p>a</p></foreignObject>", "<a href='https://logo.example/'><rect/></a>", "<text>a</text>",
        "<animate attributeName='x' to='9'/>", "<animateTransform/>", "<animateMotion/>", "<set attributeName='x' to='9'/>",
        "<circle r='9'/>", "<ellipse/>", "<line/>", "<polyline points='0,0 9,9'/>", "<svg/>", "<symbol/>", "<clipPath/>",
        "<mask/>", "<filter/>", "<pattern/>", "<linearGradient/>", "<radialGradient/>", "<metadata/>", "<switch/>",
        "<video/>", "<iframe/>", "<x:rect/>", "<svg:rect/>", "<Rect/>", "<title><rect/></title>", "<rect><rect/></rect>",
        "<path d=''><g/></path>",
        // Attributes
        "<rect onload='a()'/>", "<g onclick='a()'/>", "<g href='#a'/>", "<g xlink:href='https://logo.example/'/>",
        "<g style='fill:#fff'/>", "<g transform='scale(2)'/>", "<g opacity='.5'/>", "<g stroke='#fff'/>", "<g filter='a'/>",
        "<g clip-path='a'/>", "<g mask='a'/>", "<g xml:base='https://logo.example/'/>", "<g xmlns='http://www.w3.org/1999/xhtml'/>",
        "<g xmlns:a='http://www.w3.org/1999/xhtml'/>", "<g data-a='a'/>", "<rect rx='9'/>", "<path points='0,0'/>",
        "<title fill='#fff'>a</title>", "<defs fill='#fff'/>", "<g ID='a'/>",
        // References to paint, plain and escaped, in any attribute
        "<g fill='url(#a)'/>", "<g fill='url(https://logo.example/a.svg#a)'/>", "<g id='url(#a)'/>", "<g class='URL(#a)'/>",
        "<g id='&#x75;rl(#a)'/>", "<g id='url(\u{301}'/>", "<g caf\u{E9}='a'/>", "<caf\u{E9}/>",
        // Colours and rules
        "<g fill='red'/>", "<g fill='BLACK'/>", "<g fill='#ff'/>", "<g fill='#ffff'/>", "<g fill='#ffffffff'/>",
        "<g fill='#ggg'/>", "<g fill='#+12'/>", "<g fill='rgb(0,0,0)'/>", "<g fill='currentColor'/>", "<g fill='inherit'/>",
        "<g fill=''/>", "<g fill='#fff '/>", "<g fill='#\u{FF11}\u{FF11}\u{FF11}'/>", "<g fill-rule='inherit'/>",
        // Path commands and numbers
        "<path d='M0 0S9 9 9 0'/>", "<path d='M0 0s9 9 9 0'/>", "<path d='M0 0T9 9'/>", "<path d='M0 0t9 9'/>",
        "<path d='M0 0A9 9 0 0 1 9 9'/>", "<path d='M0 0a9 9 0 0 1 9 9'/>", "<path d='M0 0B9'/>", "<path d='L9 9'/>",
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
                     "xmlns:a='https://logo.example/'", "href='https://logo.example/'"] {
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
        "<?xml version='1.0' encoding='ISO-8859-1'?>", "<?xml version='1.0' encoding='UTF-16'?>",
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

    /// A file of entities within entities, which would unpack to gigabytes, is refused before any is.
    @Test func nestedEntitiesAreNeverUnpacked() {
        var entities = "<!ENTITY a0 'aaaaaaaaaa'>"
        for level in 1...10 {
            entities += "<!ENTITY a\(level) '\(String(repeating: "&a\(level - 1);", count: 10))'>"
        }
        let file = Data("<!DOCTYPE svg [\(entities)]>".utf8) + TestLogo.file("<title>&a10;</title>" + Self.shape)
        let start = ContinuousClock.now
        #expect(CompanyLogoFile(file) == nil)
        #expect(ContinuousClock.now - start < .seconds(1))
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
        #expect(CompanyLogoFile(file(CompanyLogoFile.byteLimit)) != nil)
        #expect(CompanyLogoFile(file(CompanyLogoFile.byteLimit + 1)) == nil)
    }

    @Test func theElementsAndTheirDepthAreBounded() {
        // The root is one of them.
        let elements = CompanyLogoFile.elementLimit - 1, depth = CompanyLogoFile.depthLimit - 2
        // Low, since an unoptimised build could take longer than the time limit for as many over the whole drawing.
        #expect(Self.image(TestLogo.file(String(repeating: "<rect width='100' height='1'/>", count: elements))) != nil)
        #expect(CompanyLogoFile(TestLogo.file(String(repeating: "<g/>", count: elements + 1))) == nil)
        func nested(_ depth: Int) -> Data {
            TestLogo.file(String(repeating: "<g>", count: depth) + Self.shape + String(repeating: "</g>", count: depth))
        }
        #expect(CompanyLogoFile(nested(depth)) != nil)
        #expect(CompanyLogoFile(nested(depth + 1)) == nil)
        #expect(CompanyLogoFile(TestLogo.file(String(repeating: "<g>", count: 40_000))) == nil)
    }

    /// Counted over the whole file, polygons and closes too.
    @Test func theNumbersAreBounded() {
        let half = CompanyLogoFile.numberLimit / 2
        let polygon = "<polygon points='" + String(repeating: "9 ", count: half) + "'/>"
        func path(_ closes: Int) -> String { "<path d='M9 9" + String(repeating: "z", count: closes) + "'/>" }
        #expect(CompanyLogoFile(TestLogo.file(polygon + path(half - 2))) != nil)
        #expect(CompanyLogoFile(TestLogo.file(polygon + path(half - 1))) == nil)
        #expect(CompanyLogoFile(TestLogo.file(polygon + polygon + "<path d='M9 9'/>")) == nil)
    }

    @Test func theDeadlineStopsTheReadAndTheDrawing() async throws {
        #expect(CompanyLogoFile(TestLogo.square, timeLimit: .zero) == nil)
        let file = try #require(CompanyLogoFile(TestLogo.square, timeLimit: .seconds(1)))
        try await Task.sleep(for: .seconds(1))
        #expect(file.image() == nil)
    }

    /// Files at the bounds, among them the costliest found. Each is drawn, or refused at the deadline: at the reader's own,
    /// and at one that ends inside a fill in this unoptimised build. The system's own fill, which nothing can stop, takes
    /// up to 3.8 seconds for the first three.
    @Test func theCostliestFilesEndInTime() throws {
        var random = SystemRandomNumberGenerator()
        func at(_ range: ClosedRange<Double> = 0...100) -> String {
            String(format: "%.3f", Double.random(in: range, using: &random))
        }
        let limit = CompanyLogoFile.numberLimit - 2
        func path(_ start: String, _ count: Int, _ next: (Bool) -> String) -> String {
            "<path fill-rule='evenodd' d='\(start)" + (0..<count).map { next($0.isMultiple(of: 2)) }.joined(separator: " ") + "'/>"
        }
        let rect = "<rect width='100' height='100'/>"
        // Each is drawn as the most lines a curve may be, nearly all of them in the drawing's rows.
        let far = path("M0 0Q", limit / 4) { "9900 \(at()) \(at()) \($0 ? 100 : 0)" }
        // Slow to compare or hash, as the reader once did: for up to 5 seconds in a fill, and 2 in names.
        func marks(_ count: Int) -> String {
            "\u{345}\u{35D}\u{35C}\u{315}\u{301}\u{316}\u{321}\u{334}".unicodeScalars.map { String(repeating: String($0), count: count) }.joined()
        }
        let files = [
            ("marks in a fill", "<g fill='\(marks(8_000))'/>"), ("marks in an id", "<g id='\(marks(8_000))'/>" + rect),
            ("marks in names", "<g a\(marks(3_100))='' b\(marks(3_100))='' c\(marks(1_600))=''/>"),
            ("flat quads", path("M0 50Q", limit / 4) { _ in "200 \(at(50...50.05)) 0 \(at(50...50.05))" }),
            ("flat quads, near", path("M0 50Q", limit / 4) { _ in "100 \(at(50...50.05)) 0 \(at(50...50.05))" }),
            ("steep quads", path("M0 0Q", limit / 4) { _ in "\(at(200...201)) \(at(200...201)) \(at(0...1)) \(at(0...1))" }),
            ("wide quads", path("M0 0Q", limit / 4) { "\(at()) \(at()) \($0 ? 100 : 0) \(at())" }),
            ("cubics", path("M0 0C", limit / 6) { "\(at()) \($0 ? 333 : -233) \(at()) \($0 ? -233 : 333) \(at()) \($0 ? 100 : 0)" }),
            ("uprights", path("M50 0", limit) { $0 ? "V100" : "V0" }),
            ("rects", String(repeating: rect, count: CompanyLogoFile.elementLimit - 1)),
            ("tall quads", path("M0 0Q", limit / 4) { "\(at()) \(at()) \(at()) \($0 ? 100 : 0)" }),
            ("quads with a far control point", far),
            ("the same under rects", far + String(repeating: rect, count: CompanyLogoFile.elementLimit - 2)),
        ]
        var times: [String] = []
        for (name, body) in files {
            let file = TestLogo.file(body)
            #expect(file.count <= CompanyLogoFile.byteLimit)
            for limit in [CompanyLogoFile.timeLimit, .milliseconds(200)] {
                let start = ContinuousClock.now
                let isDrawn = CompanyLogoFile(file, timeLimit: limit)?.image() != nil
                let time = ContinuousClock.now - start
                times.append("\(name), \(limit): \(time), \(isDrawn ? "drawn" : "nothing drawn")")
                // The last step before the deadline, and a pause of this test's thread on a busy machine.
                #expect(time < limit + .milliseconds(250), "\(name)")
            }
        }
        Attachment.record(Data(times.joined(separator: "\n").utf8), named: "company-logo-costs.txt")
    }
}
