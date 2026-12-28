import Foundation
import Testing
@testable import PillarAuth

struct AppConfigTests {
    typealias Key = AppConfig.Key
    typealias Setting = AppConfig.Setting

    let valid: [String: Any] = [
        Key.clientID: "1234-abcd.apps.googleusercontent.com",
        Key.urlScheme: "com.googleusercontent.apps.1234-abcd",
        Key.serverClientID: "5678-efgh.apps.googleusercontent.com",
        Key.serviceBaseURL: "https://pillar.example.com",
    ]

    func with(_ key: String, _ value: String) -> [String: Any] {
        var info = valid
        info[key] = value
        return info
    }

    @Test func validSettingsLoad() throws {
        let config = try AppConfig.load(from: valid).get()
        #expect(config.google == GoogleConfig(
            clientID: "1234-abcd.apps.googleusercontent.com",
            serverClientID: "5678-efgh.apps.googleusercontent.com"
        ))
        #expect(config.serviceBaseURL == URL(string: "https://pillar.example.com"))
    }

    @Test func committedPlaceholdersAreNotConfigured() {
        // The values ios/Config/Pillar.xcconfig commits.
        let info: [String: Any] = [
            Key.clientID: "",
            Key.urlScheme: "pillar-sign-in-not-configured",
            Key.serverClientID: "",
            Key.serviceBaseURL: "",
        ]
        #expect(AppConfig.load(from: info) == .failure(.missing(setting: Setting.clientID)))
    }

    @Test func missingKeysAreNotConfigured() {
        #expect(AppConfig.load(from: [:]) == .failure(.missing(setting: Setting.clientID)))
    }

    @Test func unexpandedSettingIsMissing() {
        let info = with(Key.serverClientID, "$(PILLAR_GOOGLE_SERVER_CLIENT_ID)")
        #expect(AppConfig.load(from: info) == .failure(.missing(setting: Setting.serverClientID)))
    }

    @Test func emptyServiceURLIsMissing() {
        #expect(AppConfig.load(from: with(Key.serviceBaseURL, "")) == .failure(.missing(setting: Setting.serviceBaseURL)))
    }

    @Test func clientIDMustBeGoogles() {
        #expect(AppConfig.load(from: with(Key.clientID, "not-a-client-id")) == .failure(.invalid(setting: Setting.clientID)))
        #expect(AppConfig.load(from: with(Key.serverClientID, ".apps.googleusercontent.com"))
            == .failure(.invalid(setting: Setting.serverClientID)))
    }

    @Test func schemeMustBeTheReversedClientID() {
        let info = with(Key.urlScheme, "com.googleusercontent.apps.9999-zzzz")
        #expect(AppConfig.load(from: info) == .failure(.invalid(setting: Setting.urlScheme)))
    }

    @Test func serviceURLMustBeHTTPS() {
        #expect(AppConfig.load(from: with(Key.serviceBaseURL, "http://pillar.example.com"))
            == .failure(.invalid(setting: Setting.serviceBaseURL)))
        #expect(AppConfig.load(from: with(Key.serviceBaseURL, "https://"))
            == .failure(.invalid(setting: Setting.serviceBaseURL)))
    }

    @Test func problemNamesTheSetting() {
        #expect(ConfigProblem.missing(setting: Setting.clientID).detail.contains("PILLAR_GOOGLE_IOS_CLIENT_ID"))
    }
}
