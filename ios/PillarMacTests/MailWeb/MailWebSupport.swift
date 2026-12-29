import Foundation
import PillarSync
import WebKit

// What ios/PillarTests/Mail/MailWebViewTests.swift takes from the iPhone's other test files, for PillarMacMailTests
// (ios/project.yml), which builds it for macOS with the app's mail web view code and no host app (PILLAR-379).

/// A made-up 160 by 48 PNG, the fake Gmail's newsletter logo, as ios/PillarTests/Mail/MailImagesTests.swift has it.
let logoPNG = FakeGmailServer.logo

extension TrackerHosts {
    /// A list of these hosts, read as the file is, as ios/PillarTests/Mail/RemoteImagesTests.swift has it.
    init(_ hosts: [String]) { self.init(text: hosts.joined(separator: "\n")) }
}

extension MailWebPage {
    /// The natural size of the image `logo`, as `<width>x<height>`, as ios/PillarTests/Mail/MailImagesTests.swift has it.
    func logoSize() async throws -> String {
        let value = try await webView.evaluateJavaScript("""
            (() => { const i = document.getElementById('logo'); return i ? i.naturalWidth + 'x' + i.naturalHeight : 'none'; })()
            """, in: nil, contentWorld: .defaultClient)
        return value as? String ?? String(describing: value)
    }
}
