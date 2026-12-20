import SwiftData
import SwiftUI
import VideoEditorCore
import VideoEditorUI

struct AudioRecordingInspector: View {
    @Bindable var project: AudioRecordingProject
    let context: InspectorContext

    @Environment(\.modelContext) private var modelContext
    @Environment(\.undoManager) private var undoManager

    @State private var session = AudioRecordingSession.shared
    @State private var denoiseTarget: AudioRecordingTake?
    @State private var customExportRequest: AudioExportRequest?
    @State private var quickExportRequest: AudioExportRequest?
    @State private var pendingRemoval: AudioRecordingTake?
    @State private var errorMessage: String?

    var body: some View {
        Form {
            Section("Recording Settings") {
                LabeledContent("Format") {
                    HStack(spacing: 6) {
                        Text(project.settings.format.displayName)
                        if project.settings.format.isLossless {
                            Text("Lossless")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(.green.opacity(0.16), in: Capsule())
                                .foregroundStyle(.green)
                        }
                    }
                }
                LabeledContent("Quality", value: "\(project.settings.quality.displayName) (\(project.settings.quality.detailLabel(for: project.settings.format)))")
                LabeledContent("Channels", value: project.settings.channelMode.displayName)
                LabeledContent("Laptop Audio", value: project.settings.systemAudioMode.displayName)
            }

            Section("Recorded Takes") {
                if project.visibleTakes.isEmpty {
                    Text("Click Open Audio Recorder below to record microphones or laptop audio. Takes will appear here.")
                        .foregroundStyle(.secondary)
                }
                ForEach(project.visibleTakes.sorted { $0.createdAt > $1.createdAt }) { take in
                    takeRow(take)
                }
            }

            if let errorMessage {
                Section {
                    Text(errorMessage)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
            }
        }
        .formStyle(.grouped)
        .sheet(item: $denoiseTarget) { take in
            AudioDenoiseSheet(take: take, document: context.document) {
                denoiseTarget = nil
            }
        }
        .audioExportHost(customRequest: $customExportRequest, quickExport: $quickExportRequest)
        .confirmationDialog(
            "Remove this audio take?",
            isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }),
            titleVisibility: .visible,
            presenting: pendingRemoval
        ) { take in
            Button("Remove Take", role: .destructive) {
                removeTake(take)
                pendingRemoval = nil
            }
            Button("Cancel", role: .cancel) { pendingRemoval = nil }
        } message: { take in
            Text("\"\(take.name)\" will be removed from the library. Clips already on timelines keep playing.")
        }
    }

    private func takeRow(_ take: AudioRecordingTake) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 6) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(take.name).font(.headline)
                        if take.formatEnum.isLossless {
                            Text("Lossless")
                                .font(.caption2.weight(.medium))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(.green.opacity(0.14), in: Capsule())
                                .foregroundStyle(.green)
                        }
                        if take.isDenoiseApplied {
                            Text("Denoised")
                                .font(.caption2.weight(.medium))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(.teal.opacity(0.16), in: Capsule())
                                .foregroundStyle(.teal)
                        }
                    }
                    Text("\(DurationLabel.short(take.durationSeconds)) · \(take.formatSummary)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if !take.inputSummary.isEmpty {
                        Text(take.inputSummary)
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
                Spacer(minLength: 4)
                Button(role: .destructive) {
                    pendingRemoval = take
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .help("Remove take from library")
            }

            HStack(spacing: 6) {
                Button("Add to Timeline", systemImage: "plus.rectangle.on.rectangle") {
                    addToTimeline(take)
                }
                .controlSize(.small)

                Button(take.isDenoiseApplied ? "Denoise…" : "Denoise…", systemImage: "sparkles") {
                    denoiseTarget = take
                }
                .controlSize(.small)

                Button("Export…", systemImage: "square.and.arrow.up") {
                    customExportRequest = AudioExportRequest(
                        sourceURL: take.audioURL,
                        suggestedName: take.name,
                        format: take.formatEnum,
                        quality: take.qualityEnum,
                        channelMode: take.channelModeEnum
                    )
                }
                .controlSize(.small)
            }
        }
        .padding(.vertical, 4)
    }

    private func addToTimeline(_ take: AudioRecordingTake) {
        errorMessage = nil
        guard let sequence = context.sequence else {
            errorMessage = "Create or select a sequence first."
            return
        }
        var timeline = sequence.timeline
        let start = max(0, context.state.playhead)
        let duration = max(0.1, take.durationSeconds)
        let trackID: UUID
        if let existing = timeline.tracks.first(where: { $0.kind == .audio && !$0.clips.contains(where: { $0.start < start + duration && start < $0.end }) }) {
            trackID = existing.id
        } else {
            trackID = TimelineEditor.addTrack(&timeline, kind: .audio)
        }
        let clip = Clip(
            source: take.clipSource,
            start: start,
            duration: duration,
            sourceDuration: duration
        )
        do {
            try TimelineEditor.insert(&timeline, clip: clip, on: trackID)
            sequence.editTimeline(timeline, undoManager: undoManager, actionName: "Add Audio Recording")
            context.state.selectedClipID = clip.id
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func removeTake(_ take: AudioRecordingTake) {
        take.isRemovedFromLibrary = true
        project.updatedAt = Date()
        try? modelContext.save()
    }
}

struct AudioRecordingInspectorFooter: View {
    let project: AudioRecordingProject
    let context: InspectorContext
    @State private var session = AudioRecordingSession.shared

    var body: some View {
        VStack(spacing: 8) {
            if session.isActive, session.project?.id == project.id {
                Text("\(session.phase.rawValue.capitalized) · \(session.elapsed, specifier: "%.1f")s")
                    .font(.caption)
                    .monospacedDigit()
                HStack {
                    Button("Show Recorder", systemImage: "mic.circle") {
                        AudioRecordingWindowController.shared.open(project: project, document: context.document)
                    }
                    Button("Stop & Save", systemImage: "stop.fill") {
                        Task { await session.stopRecording() }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                }
                .disabled(session.phase == .finalizing)
            } else {
                Button {
                    AudioRecordingWindowController.shared.open(project: project, document: context.document)
                } label: {
                    Label("Open Audio Recorder", systemImage: "mic.circle.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .accessibilityIdentifier("audioRecording.openWindow")
            }
        }
        .padding(10)
    }
}
