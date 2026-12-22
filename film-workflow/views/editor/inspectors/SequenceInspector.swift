import AppKit
import SwiftData
import SwiftUI
import VideoEditorCore
import VideoEditorUI

/// Sequence settings and the Render button. Renders themselves live in the
/// library's versions sheet.
struct SequenceInspector: View {
    let sequence: SequenceProject
    let document: ProjectDocument
    let onRender: () -> Void
    var onAddLanguage: (() -> Void)? = nil

    @Environment(\.modelContext) private var modelContext
    @Environment(\.undoManager) private var undoManager

    var body: some View {
        let availableLanguages = sequence.availableLanguages(in: modelContext)
        VStack(spacing: 0) {
            Form {
                SequenceSettingsView(timeline: Binding(get: { sequence.timeline }, set: {
                    sequence.editTimeline($0, undoManager: undoManager, actionName: String(localized: "Change Sequence Settings"))
                }))
                Section("Name") {
                    TextField("Name", text: Binding(get: { sequence.name }, set: { sequence.name = $0; sequence.updatedAt = Date() }))
                }
                Section {
                    Picker("Active Language", selection: Binding(
                        get: { sequence.activeLanguage },
                        set: {
                            sequence.setActiveLanguage($0)
                            try? modelContext.save()
                        }
                    )) {
                        Text(ProjectLanguageBadge.displayName("", sourceLanguage: sequence.sourceLanguage)).tag("")
                        ForEach(availableLanguages, id: \.self) { code in
                            Text(CaptionTranslationAvailability.displayName(code)).tag(code)
                        }
                    }
                    .accessibilityIdentifier("sequence.inspector.activeLanguage")
                    if let onAddLanguage {
                        Button {
                            onAddLanguage()
                        } label: {
                            Label("Add Language…", systemImage: "globe")
                        }
                        .accessibilityIdentifier("sequence.inspector.addLanguage")
                    }
                } header: {
                    Text("Language")
                } footer: {
                    Text(availableLanguages.isEmpty
                         ? "Add a language to translate video, narrative, or caption clips in this sequence."
                         : "Switching language dynamically previews and renders matching clip translations.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Section("Remotion Clips") {
                    let count = SequenceRenderService.remotionProjects(in: sequence, context: modelContext).count
                    Text(count == 0 ? "None on the timeline" : "\(count) drawn live by MotionSwift. Double-click one on the timeline to edit its composition.")
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            Divider()
            Button {
                FilmFeatureTip.sequenceRender.didPerform()
                onRender()
            } label: {
                HStack { Image(systemName: "film.stack"); Text("Render") }.frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(sequence.timeline.isEmpty)
            .filmTip(.sequenceRender, when: !sequence.timeline.isEmpty)
            .padding(10)
        }
    }
}

struct ImportedInspector: View {
    @State private var editingScene = false
    let asset: ImportedAsset

    var body: some View {
        Form {
            if asset.realityFilm != nil {
                Section("RealityKit") {
                    Button("Edit as New Take…") { editingScene = true }
                        .sheet(isPresented: $editingScene) { RealityFilmSheet(source: asset) }
                }
            }
            Section("Imported File") {
                LabeledContent("Name", value: asset.name)
                LabeledContent("Kind", value: asset.kindEnum.rawValue.capitalized)
                LabeledContent("Storage", value: asset.isReferenced ? "Referenced in place" : "Copied into film")
                if asset.durationSeconds > 0 { LabeledContent("Duration", value: "\(Int(asset.durationSeconds.rounded())) s") }
                if asset.width > 0 { LabeledContent("Size", value: "\(asset.width) × \(asset.height)") }
                LabeledContent("Original") {
                    Text(asset.originalPath).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                }
                if let url = asset.resolveURL() {
                    Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                } else {
                    Label("The file could not be found.", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                }
            }
        }
        .formStyle(.grouped)
    }
}
