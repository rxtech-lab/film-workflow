import Foundation
import Testing
import FilmCoreProtocol
@testable import FilmCore

struct MediaStagingTests {
    @Test func rollbackAndConcurrentEdits() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appending(path: UUID().uuidString)
        let path = "Remotion/film/src/Composition.tsx"
        let original = root.appending(path: path)
        try manager.createDirectory(at: original.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        try Data("one".utf8).write(to: original)
        var stage = try FilmMediaStaging(package: root)
        defer { try? manager.removeItem(at: stage.directory) }
        let file = stage.directory.appending(path: path)
        try Data("second".utf8).write(to: file, options: .atomic)
        let edits = stage.changes()
        #expect(edits.map(\.path) == [path])
        #expect(throws: RPCError.self) {
            try FilmMediaStaging.promote(edits, into: root) { throw RPCError.cancelled }
        }
        #expect(try Data(contentsOf: original) == Data("one".utf8))
        try FilmMediaStaging.promote(edits, into: root) {}
        try Data("late change".utf8).write(to: file, options: .atomic)
        stage.accept(edits)
        #expect(stage.changes().count == 1)
        try Data("another client".utf8).write(to: original, options: .atomic)
        #expect(throws: RPCError.self) {
            try FilmMediaStaging.promote(stage.changes(), into: root) {}
        }
        try stage.refresh()
        #expect(try Data(contentsOf: file) == Data("late change".utf8))
        #expect(try Data(contentsOf: original) == Data("another client".utf8))
    }

    @Test func removeOnlyPreviouslyStagedFiles() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appending(path: UUID().uuidString)
        let path = "Media/Images/test.png"
        let file = root.appending(path: path)
        try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        try Data([1,2,3]).write(to: file)
        var stage = try FilmMediaStaging(package: root)
        defer { try? manager.removeItem(at: stage.directory) }
        try manager.removeItem(at: stage.directory.appending(path: path))
        let changes = stage.changes()
        #expect(changes.count == 1)
        try FilmMediaStaging.promote(changes, into: root) {}
        stage.accept(changes)
        #expect(!manager.fileExists(atPath: file.path))
        #expect(stage.changes().isEmpty)
    }
}
