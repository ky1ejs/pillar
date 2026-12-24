import Foundation
import ImageIO
import PillarStore
import PillarSync
import UniformTypeIdentifiers
import WebKit

/// Where a mail's web view gets the bytes of its `cid:` images (FR-27): the message's own parts that its HTML
/// can show inline (`InlineImages.shownInline(in:)`), from the attachment cache. The cache reads a part from disk, or fetches
/// it from Gmail once and keeps it (decision 0053). The web view itself never reaches the network for them.
struct MailImages: Sendable {
    let messageID: String
    /// The parts a `cid:` URL may name: only those the HTML can show inline.
    let parts: [MessagePart]
    let cache: any AttachmentCaching

    init(messageID: String, parts: [MessagePart], cache: any AttachmentCaching) {
        self.messageID = messageID
        self.parts = InlineImages.shownInline(in: parts, includingResponsiveCandidates: true)
        self.cache = cache
    }

    enum Failure: Error, Equatable {
        /// No part shown inline has the Content-ID the URL names.
        case noSuchPart
        case invalidImage
    }

    /// The bytes of the part `url` names, and their MIME type. Throws `Failure.noSuchPart` for a URL that names no
    /// part, and passes on the cache's errors, such as a `URLError` when the part isn't on disk and Gmail can't be
    /// reached.
    func image(for url: URL) async throws -> (data: Data, mimeType: String) {
        guard let part = InlineImages.part(named: url, in: parts),
              let mimeType = InlineImages.imageMIMEType(of: part) else { throw Failure.noSuchPart }
        let data = try await cache.contents(messageID: messageID, partID: part.partID)
        guard Self.confirmsType(of: part, mimeType: mimeType, bytes: data) else { throw Failure.invalidImage }
        return (data, mimeType)
    }

    /// Declared images carry their type in the message. An inferred image type needs matching bytes.
    static func confirmsType(of part: MessagePart, mimeType: String, bytes: Data?) -> Bool {
        guard part.mimeType.lowercased() == "application/octet-stream" else { return true }
        guard let bytes, let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              let identifier = CGImageSourceGetType(source) as String?
        else { return false }
        return UTType(identifier)?.preferredMIMEType == mimeType
    }
}

/// Answers a mail web view's `cid:` requests from `MailImages`, so an inline image loads with no request leaving the
/// app. A request waits while the cache fetches a part that isn't on disk, and the image shows when it arrives. A
/// URL that names no part, or whose fetch fails, fails that image alone. Every other scheme is left to the web
/// view's locks (decision 0054).
@MainActor
final class MailImageSchemeHandler: NSObject, WKURLSchemeHandler {
    private let images: MailImages?
    /// Requests being answered, by the task WebKit gave. WebKit's `stop` removes one, after which it gets nothing.
    private var running: [ObjectIdentifier: Task<Void, Never>] = [:]

    init(images: MailImages?) {
        self.images = images
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        let key = ObjectIdentifier(urlSchemeTask)
        let images = images
        running[key] = Task { [weak self] in
            let result: Result<(data: Data, mimeType: String), any Error>
            do {
                guard let images, let url = urlSchemeTask.request.url else { throw MailImages.Failure.noSuchPart }
                result = .success(try await images.image(for: url))
            } catch {
                result = .failure(error)
            }
            guard let self, running.removeValue(forKey: key) != nil else { return }
            switch result {
            case .success(let image):
                urlSchemeTask.didReceive(URLResponse(
                    url: urlSchemeTask.request.url ?? URL(string: "cid:")!, mimeType: image.mimeType,
                    expectedContentLength: image.data.count, textEncodingName: nil))
                urlSchemeTask.didReceive(image.data)
                urlSchemeTask.didFinish()
            case .failure(let error):
                urlSchemeTask.didFailWithError(error)
            }
        }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {
        // The cache's fetch goes on without this request, so the part is on disk for the next time.
        running.removeValue(forKey: ObjectIdentifier(urlSchemeTask))?.cancel()
    }
}
