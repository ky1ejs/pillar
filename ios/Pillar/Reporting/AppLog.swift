import Foundation
import OSLog

/// The app's own log as a bug report attaches it (decision 0192): this launch's entries under the app's
/// subsystems, never another SDK's. The reporter reads it in the report and can leave it out.
enum AppLog {
    /// Every subsystem the app's code logs under.
    static let subsystems = ["dev.kylejs.pillar", "pillar.sync"]

    /// The entries, oldest first, one a line, or nil when there are none.
    static func text() throws -> String? {
        let store = try OSLogStore(scope: .currentProcessIdentifier)
        let lines = try store.getEntries(matching: NSPredicate(format: "subsystem IN %@", subsystems))
            .compactMap { $0 as? OSLogEntryLog }
            .map { "\($0.date.formatted(.iso8601)) \(name(of: $0.level)) \($0.category): \($0.composedMessage)" }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    private static func name(of level: OSLogEntryLog.Level) -> String {
        switch level {
        case .debug: "debug"
        case .info: "info"
        case .notice: "notice"
        case .error: "error"
        case .fault: "fault"
        default: "log"
        }
    }
}
