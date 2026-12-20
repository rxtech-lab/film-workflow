import AppKit
import SwiftData
import SwiftUI

struct RecordingMenuBarControls: View {
    @State private var session = RecordingSession.shared
    @State private var setup = RecordingSetup.shared
    @State private var documents = ProjectDocumentController.shared
    @State private var choosingFilm = false
    @State private var error: String?
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if session.isActive {
            RecordingSessionControls()
        } else if setup.isPresented {
            Text(setup.document?.displayName ?? "Recording").font(.headline)
            Button("Show Recording Setup", systemImage: "record.circle") { RecordingWindows.shared.showSetup() }
            Button("Cancel Recording Setup", role: .cancel) { setup.cancel() }
        } else {
            if let document = documents.activeFilm {
                Text(document.displayName).font(.headline)
            }
            Button("Quick Recording…", systemImage: "record.circle") {
                Task { await quickRecord(initialKind: nil) }
            }
            .disabled(choosingFilm)
            .accessibilityIdentifier("recording.quickStart")
            Button("Quick Webcam Recording…", systemImage: "web.camera") {
                Task { await quickRecord(initialKind: .webcam) }
            }
            .disabled(choosingFilm)
            .accessibilityIdentifier("recording.quickWebcam")
            Button("Quick Audio Recording…", systemImage: "mic.circle") {
                Task { await quickAudioRecord() }
            }
            .disabled(choosingFilm)
            .accessibilityIdentifier("recording.quickAudio")
            if let document = documents.activeFilm {
                Button("Show Film", systemImage: "film") {
                    openWindow(id: EditorWindowID.value, value: document.packageURL)
                    NSApp.activate()
                }
            }
            if let error { Text(error).foregroundStyle(.red) }
        }
    }

    private func quickRecord(initialKind: RecordingSourceKind?) async {
        guard !choosingFilm else { return }
        choosingFilm = true; error = nil
        defer { choosingFilm = false }
        do {
            let document: ProjectDocument
            if let active = documents.activeFilm {
                document = active
            } else {
                NSApp.activate()
                let defaultName = initialKind == .webcam ? String(localized: "Webcam Recordings") : String(localized: "Screen Recordings")
                guard let url = await documents.presentNewPanel(name: defaultName) else { return }
                document = try documents.createDocument(at: url)
                openWindow(id: EditorWindowID.value, value: url)
            }
            try setup.openQuickRecording(in: document, initialKind: initialKind)
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func quickAudioRecord() async {
        guard !choosingFilm else { return }
        choosingFilm = true; error = nil
        defer { choosingFilm = false }
        do {
            let document: ProjectDocument
            if let active = documents.activeFilm {
                document = active
            } else {
                NSApp.activate()
                guard let url = await documents.presentNewPanel(name: String(localized: "Audio Recordings")) else { return }
                document = try documents.createDocument(at: url)
                openWindow(id: EditorWindowID.value, value: url)
            }
            let context = document.container.mainContext
            let project = AudioRecordingProject(name: String(localized: "Audio Recording"))
            context.insert(project)
            try context.save()
            AudioRecordingWindowController.shared.open(project: project, document: document)
        } catch {
            self.error = error.localizedDescription
        }
    }
}
