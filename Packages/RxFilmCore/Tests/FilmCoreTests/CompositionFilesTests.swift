import Foundation
import Testing
import FilmCoreProtocol
@testable import FilmCore

struct CompositionFilesTests {
    private func withFiles(_ body: (CompositionFiles) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appending(path: "src"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = CompositionFiles(root: root)
        try files.write([(CompositionFiles.entry, "import {City} from './scenes/City';"), ("src/scenes/City.tsx", "one two two")]) {}
        try body(files)
    }

    @Test func writesAndDeletesTogether() throws {
        try withFiles { files in
            // Broken code is saved, so it can be repaired later.
            try files.write([("src/theme.ts", "export const = {")], deleting: ["src/scenes/City.tsx"]) {}
            let theme = try files.read("src/theme.ts")
            #expect(theme == "export const = {")
            #expect(throws: RPCError.self) { try files.read("src/scenes/City.tsx") }
        }
    }

    @Test func restoresEveryFileWhenSavingFails() throws {
        try withFiles { files in
            #expect(throws: RPCError.self) {
                try files.write([("src/scenes/City.tsx", "changed"), ("src/new.ts", "new")]) { throw RPCError.cancelled }
            }
            let city = try files.read("src/scenes/City.tsx")
            #expect(city == "one two two")
            #expect(throws: RPCError.self) { try files.read("src/new.ts") }
        }
    }

    @Test func editsApplyInOrderOrNotAtAll() throws {
        try withFiles { files in
            let path = "src/scenes/City.tsx"
            let edited = try files.edited([.init(path: path, oldString: "one two", newString: "three"),
                                           .init(path: CompositionFiles.entry, oldString: "City}", newString: "Town}"),
                                           .init(path: path, oldString: "three two", newString: "four")])
            #expect(edited.map(\.path) == [path, CompositionFiles.entry])
            #expect(edited[0].source == "four")
            for old in ["two", "missing", ""] {
                #expect(throws: RPCError.self) { try files.edited([.init(path: path, oldString: old, newString: "")]) }
            }
            #expect(throws: RPCError.self) { try files.edited([]) }
            let city = try files.read(path)
            #expect(city == "one two two")
        }
    }

    @Test func staysInsideTheSourceFolder() throws {
        try withFiles { files in
            let outside = files.root.deletingLastPathComponent().appending(path: UUID().uuidString)
            try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: outside) }
            try FileManager.default.createSymbolicLink(at: files.root.appending(path: "src/link"), withDestinationURL: outside)
            for path in ["src", "/src/a.ts", "src/../a.ts", "src//a.ts", "public/a.ts", "src/.hidden.ts", "src/a.css", "src/link/a.ts", "tsconfig.json"] {
                #expect(throws: RPCError.self) { try files.write([(path, "x")]) {} }
            }
            for path in [CompositionFiles.entry, "src/composition.tsx", "src/index.ts", "src/Root.tsx"] {
                #expect(throws: RPCError.self) { try files.write([], deleting: [path]) {} }
            }
            #expect(throws: RPCError.self) { try files.write([("src/a.ts", "1"), ("src/A.ts", "2")]) {} }
            #expect(throws: RPCError.self) { try files.write([("src/a.ts", " ")]) {} }
        }
    }
}
