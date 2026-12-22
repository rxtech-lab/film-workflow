import AVFoundation
import Foundation
import SwiftData
import Testing
@testable import film_workflow

@MainActor
@Suite("Recording crash recovery", .serialized)
struct RecordingCaptureTests {
    @Test func interruptedCapturesSurviveReopeningAndAreImportedOnce() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let package = root.appending(path: "Original.rxfilmstudio")
        let document = try ProjectDocument.create(at: package)
        let screen = ScreenRecordingProject(name: "Screen")
        let audio = AudioRecordingProject(name: "Podcast")
        let context = document.container.mainContext
        context.insert(screen)
        context.insert(audio)
        try context.save()

        let screenID = UUID()
        let audioID = UUID()
        let movie = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Packages/RxVideoEditor/Sources/VideoEditorCore/Resources/blank.mov")
        let relative = "Media/ScreenRecordings/\(screen.id)/\(screenID)/screen.mov"
        do {
            let screenCapture = try await RecordingCapture.begin(document, operationID: screenID, under: root)
            let audioCapture = try await RecordingCapture.begin(document, operationID: audioID, under: root)
            defer { withExtendedLifetime((screenCapture, audioCapture)) {} }
            try fm.copyItem(at: movie, to: screenCapture.directory.appending(path: "screen.mov"))
            let component = RecordingComponent(role: .screen, name: "Display", filePath: relative)
            let checkpoint = RecordingCheckpoint(operationID: screenID, projectID: screen.id, phase: "recording",
                elapsed: 2, settings: RecordingSettings(), actions: [], components: [component], pointer: [], shortcuts: [])
            try JSONEncoder().encode(checkpoint).write(to: screenCapture.directory.appending(path: "Session.json"))

            let audioCheckpoint = AudioRecordingCheckpoint(projectID: audio.id, settings: audio.settings, inputSummary: "Test input")
            try JSONEncoder().encode(audioCheckpoint).write(to: audioCapture.directory.appending(path: "Audio.json"))
            try silentStream(at: audioCapture.directory.appending(path: "mic.caf"))

            // Opening a second window or starting recovery during live capture
            // must not copy an active writer's partial take.
            await RecordingRecoveryService.recover(document, under: root)
            #expect(try RecordingCapture.interrupted(document, under: root).isEmpty)
            #expect(!fm.fileExists(atPath: package.appending(path: relative).path))
            #expect(screen.takes.isEmpty && audio.takes.isEmpty)
        }
        await document.close()
        let duplicateURL = root.appending(path: "Copy.rxfilmstudio")
        try fm.copyItem(at: package, to: duplicateURL)
        let duplicate = try ProjectDocument.open(duplicateURL)
        #expect(try RecordingCapture.interrupted(duplicate, under: root).isEmpty)
        await duplicate.close()

        let reopened = try ProjectDocument.open(package)
        #expect(try RecordingCapture.interrupted(reopened, under: root).count == 2)
        await RecordingRecoveryService.recover(reopened, under: root)
        #expect(try RecordingCapture.interrupted(reopened, under: root).isEmpty)
        #expect(fm.fileExists(atPath: package.appending(path: relative).path))
        let takeDirectory = package.appending(path: relative).deletingLastPathComponent()
        #expect(!fm.fileExists(atPath: takeDirectory.appending(path: ".capture.lock").path))
        await RecordingRecoveryService.recover(reopened, under: root)
        await reopened.close()

        let saved = try ProjectDocument.open(package)
        let recovered = try saved.container.mainContext.fetch(FetchDescriptor<RecordingTake>())
        #expect(recovered.count == 1 && recovered.first?.operationID == screenID)
        #expect(recovered.first?.isInterrupted == true)
        let tracks = try saved.container.mainContext.fetch(FetchDescriptor<AudioRecordingTake>())
        #expect(tracks.count == 1 && tracks.first?.id == audioID)
        let track = try #require(tracks.first)
        #expect(track.durationSeconds >= 0.19)
        #expect(fm.fileExists(atPath: track.audioURL.path))
        await saved.close()
    }

    private func silentStream(at url: URL) throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4800))
        buffer.frameLength = 4800
        buffer.floatChannelData?[0].initialize(repeating: 0, count: 4800)
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
        try JSONEncoder().encode(0.1).write(to: url.appendingPathExtension("offset"))
    }
}
