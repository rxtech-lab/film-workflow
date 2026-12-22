import AppKit
import FilmCoreProtocol
import Foundation
import Testing
import VideoEditorCore
@testable import film_workflow

@MainActor
struct FilmCoreAttachmentTests {
    @Test("A command-line gap edit reaches the editor and a stale export stays rejected")
    func liveRefinement() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "Refine-\(UUID()).rxfilmstudio")
        defer { try? FileManager.default.removeItem(at: url) }
        let film = try ProjectDocument.create(at: url)
        let session = try #require(film.session)
        let binary = try #require(Bundle.main.url(forAuxiliaryExecutable: "filmstudio-core"))
        let owner = try #require(FilmLockHolder.read(package: url))
        let caption = try await session.call("footage.create", params: [
            "name": .string("Cue"), "kind": .string("caption"),
            "segments": .array([.object(["text": .string("Hello"), "startMs": .int(0), "endMs": .int(800)])])
        ])
        let created = try await session.call("sequence.create", params: ["name": .string("Cut")])
        let id = try #require(created["sequenceID"]?.string)
        let edited = try await session.call("sequence.addClip", params: [
            "sequenceID": .string(id), "sourceID": try #require(caption["sourceID"]), "start": .int(1)
        ])
        let previousRevision = try #require(edited["sequenceRevision"])
        let sequence = try #require(film.editorStore.sequences.first)
        #expect(sequence.timeline.allClips.first?.start == 1)
        let response = try await Task.detached {
            let process = Process()
            let pipe = Pipe()
            process.executableURL = binary
            process.arguments = ["sequence", "close-gap", "--film", url.path, "--sequence-id", id, "--start", "0", "--json"]
            process.standardOutput = pipe
            try process.run()
            let bytes = try pipe.fileHandleForReading.readToEnd() ?? Data()
            process.waitUntilExit()
            #expect(process.terminationStatus == 0)
            return try JSONDecoder().decode(JSONValue.self, from: bytes)
        }.value
        #expect(response["sequenceID"]?.string == id)
        for _ in 0..<100 where sequence.timeline.allClips.first?.start != 0 {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(sequence.timeline.allClips.first?.start == 0)
        #expect(FilmLockHolder.read(package: url)?.pid == owner.pid)
        do {
            _ = try await session.call("sequence.render", params: [
                "sequenceID": .string(id), "expectedSequenceRevision": previousRevision
            ])
            Issue.record("Rendered a different cut than the caller requested")
        } catch let error as RPCError {
            #expect(error.code == -32020)
            #expect(error.data?["sequenceRevision"] == response["sequenceRevision"])
        }
        #expect(film.editorStore.sequenceRenders.isEmpty)
        await film.close()
    }

    @Test("The desktop can join a headless host and keep the daemon alive after it leaves")
    func headlessOwner() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "Attach-\(UUID()).rxfilmstudio")
        defer { try? FileManager.default.removeItem(at: url) }
        let host = FilmRPCClient()
        let binary = try #require(Bundle.main.url(forAuxiliaryExecutable: "filmstudio-core"))
        let handshake = try await host.connect(film: url, executable: binary, create: true)
        let owner = try #require(FilmLockHolder.read(package: url))
        let film = try await ProjectDocument.openForEditor(url)
        let session = try #require(film.session)
        try await host.disconnect()
        let info = try await session.call("film.info")
        #expect(info["sessionID"] == handshake["sessionID"])
        #expect(FilmLockHolder.read(package: url)?.pid == owner.pid)
        #expect(throws: RPCError.self) { _ = try FilmPackageLock(package: url) }
        await film.close()
        _ = try FilmPackageLock(package: url)
    }
}
