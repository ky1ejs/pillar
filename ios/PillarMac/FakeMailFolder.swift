#if DEBUG
import Foundation

/// The fake-data mode's folder: a new one for each running copy of the app, since they all share one container and a launch
/// on fakes empties its folder. So every launch starts with no mail, even with `--pillar-keep-store`.
///
/// Each copy holds a lock on `<name>.lock` beside its folder `<name>` for as long as it runs. The system lets go of the lock
/// when the process ends, however it ends, so a lock file that nothing holds is of a copy that is gone.
enum FakeMailFolder {
    /// A folder's place in `parent` for this process alone, once those of copies that are gone are removed. Nil when `parent`
    /// can't be written: the mode then works from memory.
    static func make(in parent: URL) -> URL? {
        try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        removeLeftBehind(in: parent)
        let folder = parent.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        // Before the folder is there, so no other copy finds it without its lock. Never closed.
        let lock = open(
            folder.appendingPathExtension("lock").path, O_CREAT | O_EXCL | O_RDWR | O_EXLOCK | O_NONBLOCK | O_CLOEXEC, 0o600)
        return lock >= 0 ? folder : nil
    }

    private static func removeLeftBehind(in parent: URL) {
        let files = (try? FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.pathExtension == "lock" {
            let lock = open(file.path, O_RDWR | O_EXLOCK | O_NONBLOCK | O_CLOEXEC)
            // Held by a copy that runs.
            guard lock >= 0 else { continue }
            // The folder first: without its lock file, nothing would remove it later.
            let folder = file.deletingPathExtension()
            try? FileManager.default.removeItem(at: folder)
            if !FileManager.default.fileExists(atPath: folder.path) { try? FileManager.default.removeItem(at: file) }
            close(lock)
        }
    }
}
#endif
