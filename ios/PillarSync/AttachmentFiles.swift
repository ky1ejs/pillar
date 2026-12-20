import Foundation
import PillarStore
import UniformTypeIdentifiers

/// The name an attachment's file gets on the phone, from the filename a mail gave it (FR-27, PILLAR-125).
///
/// The mail's sender picks the filename, so it is made safe before it names a file: it can't reach outside its
/// folder, hide itself, or show one type while being another.
public enum AttachmentFileName {
    /// The name of an attachment whose filename is empty, or nothing but characters that are stripped.
    static let fallback = "Attachment"

    /// The longest name, in UTF-8 bytes. File systems allow 255; this leaves room under it.
    static let maxBytes = 200

    /// `filename` as one safe path component:
    /// - path separators (`/`, `\`, `:`), control characters and invisible format characters (such as the
    ///   right-to-left override that makes `exe.pdf` read `fdp.exe`) are stripped, but not the joiners (U+200C,
    ///   U+200D) that emoji and Persian or Indic names need, then surrounding spaces and every leading dot (by
    ///   scalar, so a dot under a combining mark counts), so the name is never `.`, `..`, a hidden file or a path;
    /// - an empty result is `fallback`;
    /// - when the part's MIME type is a known type and the name's extension isn't of that type (or it has none),
    ///   the type's own extension is added, so the file opens as what Gmail says it is: `x.html` sent as
    ///   `application/pdf` becomes `x.html.pdf`. A generic type such as `application/octet-stream` keeps the name's
    ///   own extension;
    /// - a name longer than `maxBytes` is cut short before its extension.
    public static func safe(_ filename: String?, mimeType: String) -> String {
        var marksInARow = 0
        let kept = (filename ?? "").unicodeScalars.filter { scalar in
            guard joiners.contains(scalar) || !separators.contains(scalar)
                && ![.control, .format, .lineSeparator, .paragraphSeparator].contains(scalar.properties.generalCategory)
            else { return false }
            // APFS refuses a name with more than 31 combining marks in a row (EILSEQ); keep at most 30.
            marksInARow = scalar.properties.canonicalCombiningClass == .notReordered ? 0 : marksInARow + 1
            return marksInARow <= 30
        }
        var name = String(String.UnicodeScalarView(kept))
        repeat {
            name = name.trimmingCharacters(in: .whitespaces)
            while name.unicodeScalars.first == "." { name.unicodeScalars.removeFirst() }
        } while name.first?.isWhitespace == true
        if name.isEmpty { name = fallback }
        return shortened(withTypeExtension(name, mimeType: mimeType))
    }

    private static let separators: Set<Unicode.Scalar> = ["/", "\\", ":"]
    private static let joiners: Set<Unicode.Scalar> = ["\u{200C}", "\u{200D}"]

    private static func withTypeExtension(_ name: String, mimeType: String) -> String {
        guard let declared = UTType(mimeType: mimeType.lowercased()), !declared.isDynamic, declared != .data,
              let typeExtension = declared.preferredFilenameExtension
        else { return name }
        let ownExtension = (name as NSString).pathExtension
        if !ownExtension.isEmpty, let named = UTType(filenameExtension: ownExtension), named.conforms(to: declared) {
            return name
        }
        return name + "." + typeExtension
    }

    private static func shortened(_ name: String) -> String {
        guard name.utf8.count > maxBytes else { return name }
        let ownExtension = (name as NSString).pathExtension
        let suffix = ownExtension.isEmpty || ownExtension.utf8.count > 20 ? "" : "." + ownExtension
        var stem = name.unicodeScalars.dropLast(suffix.unicodeScalars.count), bytes = String(stem).utf8.count
        while bytes + suffix.utf8.count > maxBytes { bytes -= UTF8.width(stem.removeLast()) }
        return (stem.isEmpty ? fallback : String(stem)) + suffix
    }
}

extension AttachmentFileName {
    /// Links `bytes`, a cache file, as `<the cache's file>.named/<safe name>` beside it, so the name stays inside
    /// the cache's folder, and goes when the cache removes the message's files or every file on sign-out. A
    /// second request finds the link on disk. The caller keeps the file from eviction until this returns.
    static func link(_ bytes: URL, filename: String?, mimeType: String) throws -> URL {
        let folder = bytes.deletingLastPathComponent()
            .appending(path: bytes.lastPathComponent + ".named", directoryHint: .isDirectory)
        let named = folder.appending(path: safe(filename, mimeType: mimeType), directoryHint: .notDirectory)
        let files = FileManager.default
        if files.fileExists(atPath: named.path(percentEncoded: false)) { return named }
        // Not intermediate: if sign-out removed the message's folder since, this fails rather than make it again.
        do {
            try files.createDirectory(at: folder, withIntermediateDirectories: false)
        } catch CocoaError.fileWriteFileExists {
            // Made by an earlier request, for this name or another.
        }
        do {
            // A hard link: the bytes stay on disk once, with the cache file's protection.
            try files.linkItem(at: bytes, to: named)
        } catch CocoaError.fileWriteFileExists {
            // Another request for the same part made it first.
        }
        return named
    }
}

extension AttachmentCaching {
    /// For caches that don't evict, such as the fake: reads the file `file(messageID:partID:)` gives. The live
    /// cache reads it while the part is still protected.
    public func contents(messageID: String, partID: String) async throws -> Data {
        try Data(contentsOf: try await file(messageID: messageID, partID: partID))
    }

    /// For caches that don't evict, such as the fake: links the file `file(messageID:partID:)` gives. The live
    /// cache does this while the part is still protected.
    public func file(messageID: String, partID: String, filename: String?, mimeType: String) async throws -> URL {
        try AttachmentFileName.link(
            try await file(messageID: messageID, partID: partID), filename: filename, mimeType: mimeType)
    }

    /// For caches that don't keep files on disk between requests, such as the fake: every part.
    public func partsNotOnDisk(_ parts: [PartKey]) async -> [PartKey] { parts }

    /// For caches that don't keep files on disk between requests, such as the fake: a request.
    public func prefetch(messageID: String, partID: String) async throws {
        _ = try await file(messageID: messageID, partID: partID)
    }
}
