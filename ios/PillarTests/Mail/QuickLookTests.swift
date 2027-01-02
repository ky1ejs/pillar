import Foundation
import QuickLook
import Testing
import UIKit
@testable import Pillar

@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct QuickLookTests {
    /// FR-25, FR-26, FR-27: an HTML or SVG attachment opened in Quick Look loads none of its remote content, and
    /// a script in it that would fetch from the listener makes no connection either.
    @Test(arguments: ["mail.html", "mail.svg"])
    func quickLookLoadsNoRemoteContent(name: String) async throws {
        let listener = try await PixelListener()
        defer { listener.stop() }
        let base = "http://127.0.0.1:\(listener.port)"
        let script = "<script>fetch('\(base)/script'); new Image().src = '\(base)/script.png'</script>"
        let body = name.hasSuffix(".svg")
            ? "<svg xmlns='http://www.w3.org/2000/svg'><image href='\(base)/svg.png' width='9' height='9'/>\(script)</svg>"
            : MailWebPageTests.remoteMail(port: listener.port, httpsImages: true) + script
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: name)
        try Data(body.utf8).write(to: file)

        let host = try ImageHost()
        defer { host.close() }
        let preview = QLPreviewController(), source = QuickLookPreview.Coordinator(url: file)
        preview.dataSource = source
        host.window.rootViewController?.present(preview, animated: false)
        try await Task.sleep(for: .seconds(3))
        #expect(preview.currentPreviewItem != nil, "Quick Look didn't take the file")
        #expect(listener.connections == 0, "Quick Look made \(listener.connections) connection(s)")
    }
}
