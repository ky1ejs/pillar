import Foundation
import Testing
@testable import PillarMac

struct FakeMailFolderTests {
    private let files = FileManager.default

    /// Copies of the app that run at once each get a folder, and one that starts leaves the others' alone. A lock counts
    /// within a process as it does between two.
    @Test func eachRunningCopyHasAFolderThatNoOtherRemoves() throws {
        let parent = files.temporaryDirectory.appending(path: "Fakes-\(UUID().uuidString)")
        defer { try? files.removeItem(at: parent) }
        let first = try #require(FakeMailFolder.make(in: parent))
        let mail = first.appending(path: "PillarFake/Mail.sqlite")
        try write(mail)

        let second = try #require(FakeMailFolder.make(in: parent))

        #expect(second != first)
        #expect(files.fileExists(atPath: mail.path))
        #expect(!files.fileExists(atPath: second.path), "A new copy's folder isn't empty")
    }

    @Test func aLaunchRemovesWhatCopiesThatAreGoneLeft() throws {
        let parent = files.temporaryDirectory.appending(path: "Fakes-\(UUID().uuidString)")
        defer { try? files.removeItem(at: parent) }
        // As a copy leaves it when it ends: its lock file, with nothing holding it. One ended before it made its folder.
        try write(parent.appending(path: "gone/PillarFake/Mail.sqlite"))
        try write(parent.appending(path: "gone.lock"))
        try write(parent.appending(path: "early.lock"))

        let folder = try #require(FakeMailFolder.make(in: parent))

        #expect(try files.contentsOfDirectory(atPath: parent.path) == [folder.lastPathComponent + ".lock"])
    }

    @Test func aPlaceThatCantBeWrittenGivesNoFolder() throws {
        let file = files.temporaryDirectory.appending(path: "Fakes-\(UUID().uuidString)")
        defer { try? files.removeItem(at: file) }
        try write(file)
        #expect(FakeMailFolder.make(in: file) == nil)
    }

    private func write(_ file: URL) throws {
        try files.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("kept".utf8).write(to: file)
    }
}
