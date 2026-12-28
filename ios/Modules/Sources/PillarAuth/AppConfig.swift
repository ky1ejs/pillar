import Foundation

/// The Google OAuth clients sign-in uses.
public struct GoogleConfig: Equatable, Sendable {
    /// The iOS client's ID.
    package var clientID: String
    /// The web client's ID. Google issues the server auth code to it, for the mail service to exchange.
    package var serverClientID: String
}

/// The settings the app reads from its Info.plist, which `ios/Config/Pillar.xcconfig` fills in.
public struct AppConfig: Equatable, Sendable {
    public var google: GoogleConfig
    /// The mail service's base URL, such as `https://pillar.example.ts.net`.
    public var serviceBaseURL: URL

    /// Info.plist keys, each filled from the build setting of the same meaning.
    enum Key {
        static let clientID = "PillarGoogleClientID"
        static let urlScheme = "PillarGoogleURLScheme"
        static let serverClientID = "PillarGoogleServerClientID"
        static let serviceBaseURL = "PillarServiceBaseURL"
    }

    /// Reads and checks the settings. Fails on an empty or placeholder value, a client ID that isn't Google's
    /// form, a URL scheme that isn't the iOS client ID reversed, or a service URL that isn't https.
    public static func load(from info: [String: Any]) -> Result<AppConfig, ConfigProblem> {
        func value(_ key: String, _ setting: String) -> Result<String, ConfigProblem> {
            let raw = (info[key] as? String)?.trimmingCharacters(in: .whitespaces) ?? ""
            // An unexpanded $(...) means the build setting doesn't exist at all.
            if raw.isEmpty || raw.contains("$(") { return .failure(.missing(setting: setting)) }
            return .success(raw)
        }

        let clientID: String, urlScheme: String, serverClientID: String, baseURL: String
        do {
            clientID = try value(Key.clientID, Setting.clientID).get()
            urlScheme = try value(Key.urlScheme, Setting.urlScheme).get()
            serverClientID = try value(Key.serverClientID, Setting.serverClientID).get()
            baseURL = try value(Key.serviceBaseURL, Setting.serviceBaseURL).get()
        } catch {
            return .failure(error)
        }

        guard let clientPrefix = googleClientPrefix(clientID) else {
            return .failure(.invalid(setting: Setting.clientID))
        }
        guard googleClientPrefix(serverClientID) != nil else {
            return .failure(.invalid(setting: Setting.serverClientID))
        }
        guard urlScheme == reversedClientScheme + clientPrefix else {
            return .failure(.invalid(setting: Setting.urlScheme))
        }
        guard let url = URL(string: baseURL), url.scheme == "https", let host = url.host(), !host.isEmpty else {
            return .failure(.invalid(setting: Setting.serviceBaseURL))
        }
        return .success(AppConfig(
            google: GoogleConfig(clientID: clientID, serverClientID: serverClientID),
            serviceBaseURL: url
        ))
    }

    /// Build setting names, as `Pillar.xcconfig` spells them.
    public enum Setting {
        public static let clientID = "PILLAR_GOOGLE_IOS_CLIENT_ID"
        static let urlScheme = "PILLAR_GOOGLE_URL_SCHEME"
        static let serverClientID = "PILLAR_GOOGLE_SERVER_CLIENT_ID"
        static let serviceBaseURL = "PILLAR_SERVICE_BASE_URL"
    }

    private static let clientSuffix = ".apps.googleusercontent.com"
    private static let reversedClientScheme = "com.googleusercontent.apps."

    /// The part of a Google client ID before `.apps.googleusercontent.com`, or nil if it isn't one.
    private static func googleClientPrefix(_ id: String) -> String? {
        guard id.hasSuffix(clientSuffix) else { return nil }
        let prefix = String(id.dropLast(clientSuffix.count))
        guard !prefix.isEmpty, !prefix.contains("."), !prefix.contains("/") else { return nil }
        return prefix
    }
}

/// Why sign-in isn't configured.
public enum ConfigProblem: Error, Equatable, Sendable {
    case missing(setting: String)
    case invalid(setting: String)

    /// One line for the sign-in screen, naming the build setting to fix.
    public var detail: String {
        switch self {
        case .missing(let setting): "\(setting) isn't set."
        case .invalid(let setting): "\(setting) isn't valid."
        }
    }
}
