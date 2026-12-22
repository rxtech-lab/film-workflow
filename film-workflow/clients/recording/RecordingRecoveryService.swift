import AVFoundation
import SwiftData
import VideoEditorCore

nonisolated struct RecordingCheckpoint: Codable {
    var version = 1
    var operationID: UUID
    var projectID: UUID
    var phase: String
    var elapsed: Double
    var settings: RecordingSettings
    var actions: [RecordingAction]
    var components: [RecordingComponent]
    var pointer: [RecordingPointerSample]
    var shortcuts: [TextCue]
    var takeID: UUID?
    var pointersBySource: [String: [RecordingPointerSample]]?
}

@MainActor enum RecordingRecoveryService {
    static func recover(_ document: ProjectDocument, under base: URL? = nil) async {
        // A legacy film may already contain an interrupted Session.json. Read
        // and update its private projection only, like a newly staged capture.
        let root = document.storage.packageURL.appendingPathComponent("Media/ScreenRecordings")
        if let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) {
            let checkpoints = files.compactMap { $0 as? URL }.filter { $0.lastPathComponent == "Session.json" }
            for url in checkpoints {
                do {
                    if try await recoverScreen(url, capture: nil, in: document) { try await document.session?.flush() }
                } catch { report(error) }
            }
        }
        do {
            for capture in try RecordingCapture.interrupted(document, under: base) {
                do {
                    let audio = capture.directory.appending(path: "Audio.json")
                    if FileManager.default.fileExists(atPath: audio.path) {
                        let checkpoint = try JSONDecoder().decode(AudioRecordingCheckpoint.self, from: Data(contentsOf: audio))
                        let id = checkpoint.projectID
                        let query = FetchDescriptor<AudioRecordingProject>(predicate: #Predicate { $0.id == id })
                        guard let project = try document.container.mainContext.fetch(query).first else { continue }
                        if !project.takes.contains(where: { $0.id == capture.operationID }) {
                            let streams = try checkpoint.streams(in: capture.directory)
                            _ = try await checkpoint.publish(streams, from: capture, to: document, project: project, recovered: true)
                        }
                    } else {
                        let session = capture.directory.appending(path: "Session.json")
                        guard FileManager.default.fileExists(atPath: session.path),
                              try await recoverScreen(session, capture: capture, in: document) else { continue }
                    }
                    // Preserve recovery data on import failure or revision conflict.
                    try await document.session?.flush()
                    try capture.remove()
                } catch { report(error) }
            }
        } catch { report(error) }
    }

    private static func report(_ error: Error) {
        RecordingSources.shared.error = "A recording needs recovery: \(error.localizedDescription)"
    }

    private static func recoverScreen(_ url: URL, capture: RecordingCapture?, in document: ProjectDocument) async throws -> Bool {
        var checkpoint = try JSONDecoder().decode(RecordingCheckpoint.self, from: Data(contentsOf: url))
        guard checkpoint.takeID == nil, checkpoint.phase != "idle", checkpoint.version == 1 else { return false }
        let id = checkpoint.projectID
        let query = FetchDescriptor<ScreenRecordingProject>(predicate: #Predicate { $0.id == id })
        guard let project = try document.container.mainContext.fetch(query).first else { return false }
        if let capture {
            guard checkpoint.operationID == capture.operationID else { throw CocoaError(.fileReadCorruptFile) }
            let staged = document.storage.absoluteURL(for: capture.screenPath(id)).appending(path: "Session.json")
            if let data = try? Data(contentsOf: staged),
               let prior = try? JSONDecoder().decode(RecordingCheckpoint.self, from: data),
               prior.operationID == capture.operationID, prior.phase == "idle" { return true }
        }

        func stage() throws -> URL {
            try capture?.stageScreen(id, in: document) ?? url.deletingLastPathComponent()
        }
        let destination: URL
        if let saved = project.takes.first(where: { $0.operationID == checkpoint.operationID }) {
            // A crash can occur between the import acknowledgement and cleanup.
            if capture != nil { return true }
            checkpoint.takeID = saved.id
            destination = url.deletingLastPathComponent()
        } else if checkpoint.settings.mode == .actions, checkpoint.components.isEmpty {
            destination = try stage()
            // Keep recovered actions as a revision. Never overwrite a newer edit.
            try JSONEncoder().encode(checkpoint.actions).write(to: destination.appending(path: "Recovered-Actions.json"), options: .atomic)
            if project.actions.isEmpty { project.actions = checkpoint.actions }
        } else {
            let isWebcam = checkpoint.settings.isWebcam || !checkpoint.components.contains { $0.role == .screen }
            var components: [RecordingComponent] = []
            for var component in checkpoint.components {
                let file: URL
                if let capture {
                    let name = (component.filePath as NSString).lastPathComponent
                    guard !name.isEmpty, name != ".", name != "..",
                          component.filePath == capture.screenPath(id) + "/" + name else { continue }
                    file = capture.directory.appending(path: name)
                } else {
                    file = document.storage.absoluteURL(for: component.filePath)
                }
                let media = AVURLAsset(url: file)
                guard let duration = try? await media.load(.duration), duration.seconds.isFinite, duration.seconds > 0 else { continue }
                component.duration = duration.seconds
                var presentation = project.presentation
                presentation.pointer = component.role == .screen ? checkpoint.pointersBySource?[component.sourceID] ?? checkpoint.pointer : checkpoint.pointer
                presentation.timeOffset = component.start
                presentation.sourceAspectRatio = Double(component.width) / Double(max(1, component.height))
                if component.role == .camera {
                    presentation.role = .camera
                    presentation.cameraFillsFrame = isWebcam
                    component.presentation = presentation
                }
                if component.role == .screen { presentation.role = .screen; component.presentation = presentation }
                components.append(component)
            }
            guard !components.isEmpty, project.modelContext != nil, !project.isDeleted else { return false }
            destination = try stage()
            let take = RecordingTake(name: project.name + " · Recovered Take")
            take.operationID = checkpoint.operationID
            take.duration = components.map { $0.start + $0.duration }.max() ?? checkpoint.elapsed
            if !isWebcam {
                if let path = try RecordingTimelineService.writeTransparentPixel(directory: destination, storage: document.storage) {
                    components += RecordingComponentBuilder.cursors(for: components, path: path, defaults: project.presentation)
                }
                components.append(.init(role: .shortcuts, name: "Shortcuts", filePath: "", duration: take.duration, cues: checkpoint.shortcuts))
            }
            take.components = components
            take.isInterrupted = true
            take.project = project
            take.actionsData = try JSONEncoder().encode(checkpoint.actions)
            document.container.mainContext.insert(take)
            checkpoint.takeID = take.id
        }
        checkpoint.phase = "idle"
        try JSONEncoder().encode(checkpoint).write(to: destination.appending(path: "Session.json"), options: .atomic)
        try document.container.mainContext.save()
        return true
    }
}
