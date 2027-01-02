import Foundation

/// Why Gmail refused a call, as Gmail's machine-readable codes only: `error.errors[0].reason` (the older form, such
/// as `accessNotConfigured` or `insufficientPermissions`), `error.status` (such as `PERMISSION_DENIED`) and each
/// `error.details[].reason` (the newer form, such as `SERVICE_DISABLED` or `ACCESS_TOKEN_SCOPE_INSUFFICIENT`).
///
/// Nothing else of Gmail's answer is kept but its `Retry-After`: not its message text, which can quote the request, and not the details'
/// metadata, which names the Google Cloud project. A code is kept only if it looks like one (letters, digits, `_`,
/// `.` and `-`, at most 64 characters), so free text can't pass through it into a log, the inbox or a bug report.
public struct GmailErrorReason: Sendable, Equatable, CustomStringConvertible {
    /// `error.errors[0].reason`.
    public var reason: String?
    /// `error.status`, the gRPC-style status name.
    public var status: String?
    /// Each `error.details[].reason`, in order, at most `maxDetails`.
    public var details: [String]
    /// The answer's `Retry-After`, when it is a number of seconds: how long Gmail asks to be left alone.
    public var retryAfter: Duration?

    static let maxDetails = 4

    public init(reason: String? = nil, status: String? = nil, details: [String] = []) {
        self.reason = Self.code(reason)
        self.status = Self.code(status)
        self.details = details.compactMap(Self.code).prefix(Self.maxDetails).map { $0 }
    }

    /// Every code, once each, in the order above.
    public var codes: [String] {
        var seen: [String] = []
        for code in [reason, status].compactMap({ $0 }) + details where !seen.contains(code) { seen.append(code) }
        return seen
    }

    /// The codes joined, such as `accessNotConfigured, PERMISSION_DENIED, SERVICE_DISABLED`.
    public var description: String { codes.joined(separator: ", ") }

    /// What the codes mean for the app.
    public var kind: Kind {
        let codes = Set(codes)
        if !codes.isDisjoint(with: ["accessNotConfigured", "SERVICE_DISABLED"]) { return .apiDisabled }
        if !codes.isDisjoint(with: ["insufficientPermissions", "ACCESS_TOKEN_SCOPE_INSUFFICIENT"]) {
            return .missingScope
        }
        if !codes.isDisjoint(with: ["rateLimitExceeded", "userRateLimitExceeded", "RATE_LIMIT_EXCEEDED"]) {
            return .rateLimited
        }
        return .other
    }

    public enum Kind: Sendable, Equatable {
        /// The Gmail API isn't enabled in the Google Cloud project that owns the app's OAuth client.
        case apiDisabled
        /// The access token doesn't carry a scope the call needs.
        case missingScope
        /// A per-user or per-project rate limit, still hit after the client's retries.
        case rateLimited
        /// Anything else, such as a policy refusal.
        case other
    }

    /// The reason in a Gmail error body, or nil if the body isn't one or names no code.
    static func parse(_ body: Data) -> GmailErrorReason? {
        guard let decoded = try? JSONDecoder().decode(Body.self, from: body) else { return nil }
        let reason = GmailErrorReason(
            reason: decoded.error.errors?.first?.reason,
            status: decoded.error.status,
            details: decoded.error.details?.compactMap(\.reason) ?? []
        )
        return reason.codes.isEmpty ? nil : reason
    }

    private static func code(_ value: String?) -> String? {
        guard let value, (1...64).contains(value.count),
              value.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return nil }
        return value
    }

    private static let allowed = CharacterSet(charactersIn:
        "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.-")

    /// Gmail's error body, with only the fields kept. `message`, `errors[].message` and `details[].metadata` are
    /// never decoded. Each field is read on its own, so one that is missing or of the wrong type (a number for a
    /// reason, an object for a list) loses only itself, never the codes beside it.
    private struct Body: Decodable {
        struct Error: Decodable {
            struct Item: Decodable {
                var reason: String?

                init(from decoder: any Decoder) throws {
                    let container = try? decoder.container(keyedBy: CodingKeys.self)
                    reason = try? container?.decodeIfPresent(String.self, forKey: .reason)
                }

                private enum CodingKeys: String, CodingKey { case reason }
            }

            var errors: [Item]?
            var status: String?
            var details: [Item]?

            init(from decoder: any Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                errors = Self.items(container, .errors)
                status = try? container.decodeIfPresent(String.self, forKey: .status)
                details = Self.items(container, .details)
            }

            /// The list's items, each read leniently; nil if the field isn't a list.
            private static func items(_ container: KeyedDecodingContainer<CodingKeys>, _ key: CodingKeys) -> [Item]? {
                guard var list = try? container.nestedUnkeyedContainer(forKey: key) else { return nil }
                var items: [Item] = []
                while !list.isAtEnd {
                    // Item's decoder never throws, so each element is consumed and the loop moves on.
                    guard let item = try? list.decode(Item.self) else { break }
                    items.append(item)
                }
                return items
            }

            private enum CodingKeys: String, CodingKey { case errors, status, details }
        }

        var error: Error
    }
}
