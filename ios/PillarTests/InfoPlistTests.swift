import Foundation
import Testing

/// A build's Info.plist with made-up sign-in settings, under the keys `AppConfig` reads.
let configuredInfo: [String: any Sendable] = [
    "PillarGoogleClientID": "1234-abcd.apps.googleusercontent.com",
    "PillarGoogleURLScheme": "com.googleusercontent.apps.1234-abcd",
    "PillarGoogleServerClientID": "5678-efgh.apps.googleusercontent.com",
    "PillarServiceBaseURL": "https://pillar.example.com",
]

struct InfoPlistTests {
    @Test func builtInfoPlistCarriesTheSettings() throws {
        // The test host is the app, so this is the Info.plist the build made from Pillar.xcconfig.
        let info = try #require(Bundle.main.infoDictionary)
        for key in configuredInfo.keys {
            let value = try #require(info[key] as? String, "\(key) is missing")
            #expect(!value.contains("$("), "\(key) wasn't expanded")
        }
        // Google Sign-In needs the reversed client ID registered as a URL scheme.
        let types = try #require(info["CFBundleURLTypes"] as? [[String: Any]])
        let schemes = types.flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] }
        #expect(schemes.contains(info["PillarGoogleURLScheme"] as? String ?? "-"))
        // iOS offers only apps that take `mailto:` as the default mail app.
        #expect(schemes.contains("mailto"))
    }
}
