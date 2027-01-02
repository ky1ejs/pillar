import Foundation

/// An error whose `String(describing:)` holds codes only: no mail, address, file name or server's message.
public protocol LogSafeError: Error {}

extension GmailError: LogSafeError {}
extension AccessTokenError: LogSafeError {}

/// What a log line may say about an error. Bug reports attach the app's log (decision 0192), and another error's
/// own description can quote mail or a file's name, so it gives only its type, domain and code.
public func logDescription(of error: any Error) -> String {
    switch error {
    case GmailError.http(let status, let reason):
        return "GmailError.http status=\(status) reason=\(reason?.description ?? "none")"
    case let error as any LogSafeError:
        return "\(type(of: error)).\(error)"
    case let error as URLError:
        return "URLError code=\(error.code.rawValue)"
    default:
        let bridged = error as NSError
        return "\(type(of: error)) domain=\(bridged.domain) code=\(bridged.code)"
    }
}
