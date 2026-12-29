import CoreGraphics
import Foundation
import ImageIO
import PillarSync
import SwiftUI
import Synchronization
import Testing
import UniformTypeIdentifiers

// The files in this folder are compiled into the app's tests too (ios/project.yml), so they use only what the modules
// make public.

/// Made-up sites that answer from a closure and record every request made of them. No test reaches the network.
final class RecordingSites: RemoteImageTransport {
    struct Reply: Sendable {
        var status = 200
        var headers: [String: String] = [:]
        var chunks: [Data] = []

        static func image(_ data: Data) -> Reply { Reply(chunks: [data]) }
        static func page(_ html: String) -> Reply {
            Reply(headers: ["Content-Type": "text/html; charset=utf-8"], chunks: [Data(html.utf8)])
        }
        static func redirect(_ location: String, status: Int = 301) -> Reply {
            Reply(status: status, headers: ["Location": location])
        }
        static let missing = Reply(status: 404)
    }

    private let answer: @Sendable (URL) async throws -> Reply
    private let recorded = Mutex<[URLRequest]>([])
    private let chunksRead = Mutex(0)

    init(_ answer: @escaping @Sendable (URL) async throws -> Reply) { self.answer = answer }

    /// Waits about `duration` for an answer that is held, even in a cancelled task, which ignores its cancellation as
    /// an answer already on its way would. A cancelled task's `Task.sleep` returns at once, so a hold that loops on
    /// `try? await Task.sleep` spins on its thread. Three such holds, after a sign-out cancelled them, took every
    /// thread of the cooperative pool on GitHub's 3-core runner, and the test that waited for the sign-out hung for good
    /// (PILLAR-339). The sleep in a task of its own, never cancelled, gives the thread back.
    static func hold(for duration: Duration) async {
        await Task.detached { try? await Task.sleep(for: duration) }.value
    }

    var requests: [URLRequest] { recorded.withLock { $0 } }
    var urls: [String] { requests.compactMap { $0.url?.absoluteString } }
    /// How many chunks of bodies were read.
    var read: Int { chunksRead.withLock { $0 } }

    func open(_ request: URLRequest, trackers: TrackerHosts) async throws
        -> (response: URLResponse, body: AsyncThrowingStream<Data, any Error>) {
        recorded.withLock { $0.append(request) }
        let url = try #require(request.url)
        let reply = try await answer(url)
        let response = try #require(HTTPURLResponse(
            url: url, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers))
        let next = Mutex(0)
        return (response, AsyncThrowingStream { [self] in
            let index = next.withLock { index in
                defer { index += 1 }
                return index
            }
            guard index < reply.chunks.count else { return nil }
            chunksRead.withLock { $0 += 1 }
            return reply.chunks[index]
        })
    }
}

/// Images made in the tests.
enum TestImage {
    /// A PNG in sRGB, `width` by `height` pixels, as `draw` draws it.
    static func png(_ width: Int, _ height: Int, draw: (CGContext) -> Void) -> Data {
        let file = NSMutableData()
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let destination = CGImageDestinationCreateWithData(file, UTType.png.identifier as CFString, 1, nil)
        else { return Data() }
        draw(context)
        guard let image = context.makeImage() else { return Data() }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? file as Data : Data()
    }

    static func read(_ data: Data) -> CGImage? {
        CGImageSourceCreateWithData(data as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
    }
}

/// Icons made in the tests.
enum TestIcon {
    static let color = Color(.sRGB, red: 1, green: 0, blue: 1)

    /// A PNG of one colour, `width` by `height` pixels.
    static func png(_ width: Int, _ height: Int) -> Data {
        TestImage.png(width, height) { context in
            context.setFillColor(red: 1, green: 0, blue: 1, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
    }

    /// A square image `side` pixels wide as a file of `type`; a PNG is interlaced, which takes the most memory to read.
    static func file(_ type: UTType, side: Int) throws -> Data {
        let image = try #require(TestImage.read(png(side, side)))
        let file = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(file, type.identifier as CFString, 1, nil))
        let interlaced = [kCGImagePropertyPNGDictionary: [kCGImagePropertyPNGInterlaceType: 1]]
        CGImageDestinationAddImage(destination, image, type == .png ? interlaced as CFDictionary : nil)
        #expect(CGImageDestinationFinalize(destination))
        return file as Data
    }

    /// An `.ico` file holding a square PNG of each of `sides` pixels.
    static func ico(_ sides: [Int]) -> Data {
        func bytes(_ value: Int, _ count: Int) -> Data { Data((0..<count).map { UInt8(value >> (8 * $0) & 0xFF) }) }
        let images = sides.map { png($0, $0) }
        var file = bytes(0, 2) + bytes(1, 2) + bytes(images.count, 2)
        var offset = 6 + 16 * images.count
        for (side, image) in zip(sides, images) {
            // The format gives a side of 256 or more as 0.
            let listed = side < 256 ? side : 0
            file += bytes(listed, 1) + bytes(listed, 1) + bytes(0, 2) + bytes(1, 2) + bytes(32, 2)
            file += bytes(image.count, 4) + bytes(offset, 4)
            offset += image.count
        }
        return images.reduce(file, +)
    }

    /// The pixel size of `data`'s image, as `<width>x<height>`.
    static func size(_ data: Data?) -> String? {
        data.flatMap(TestImage.read).map { "\($0.width)x\($0.height)" }
    }
}

/// Made-up logo files.
enum TestLogo {
    static let color = Color(.sRGB, red: 0, green: 0.8, blue: 0.2)

    /// A file with `body` in a drawing of 100 by 100 units, `root` among the root's attributes.
    static func file(_ body: String, viewBox: String? = "0 0 100 100", root: String = "") -> Data {
        let box = viewBox.map { " viewBox=\"\($0)\"" } ?? ""
        return Data("<svg xmlns=\"http://www.w3.org/2000/svg\"\(box) \(root)>\(body)</svg>".utf8)
    }

    /// One colour all over.
    static let square = file("<rect width=\"100\" height=\"100\" fill=\"#00cc33\"/>")
}
