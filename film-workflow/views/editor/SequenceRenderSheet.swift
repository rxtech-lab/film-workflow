import AppKit
import SwiftData
import SwiftUI
import VideoEditorCore
import VideoEditorUI

/// Output choices before a sequence render, in two tabs: Video holds the
/// codecs, size, container and destination; Captions holds how caption clips
/// reach the movie and whether caption files are saved beside it. Menu
/// pickers throughout; the last choices are remembered across films.
struct SequenceRenderSheet: View {
    let sequence: SequenceProject
    let language: String
    let onRender: (TimelineExporter.Options, CaptionRenderRequest, SequenceRenderDestination, BlenderExportSnapshot) -> Void
    let onCancel: () -> Void
    /// Returns to the page before this one, when there is one.
    let onBack: (() -> Void)?

    @Environment(\.modelContext) private var modelContext
    @Environment(\.undoManager) private var undoManager
    @State private var options = SequenceRenderDefaults.options
    @State private var captions = SequenceRenderDefaults.captions
    @State private var captionStyle: TextStyle
    /// Set once the sheet has adopted the sequence's own caption choices, so
    /// that adoption does not read as the user picking a language.
    @State private var didAdoptCaptions = false
    /// The caption languages the sheet opened with. Showing them is not a
    /// choice, so they are not written to the clips.
    @State private var adoptedLanguages: [String]?
    @State private var destination: DestinationChoice = SequenceRenderDefaults.folder.map { .folder($0) } ?? .film
    @State private var tab: Tab = .video
    @State private var pendingSnapshot: BlenderExportSnapshot?
    @State private var preflightError: String?

    enum Tab: Hashable {
        case video
        case captions
    }

    init(sequence: SequenceProject, language: String, onRender: @escaping (TimelineExporter.Options, CaptionRenderRequest, SequenceRenderDestination, BlenderExportSnapshot) -> Void, onCancel: @escaping () -> Void, onBack: (() -> Void)? = nil) {
        self.sequence = sequence
        self.language = language
        self.onBack = onBack
        self.onRender = onRender
        self.onCancel = onCancel
        _captionStyle = State(initialValue: SequenceCaptionSources.effectiveStyle(in: sequence))
    }

    private var hasCaptions: Bool { SequenceCaptionSources.hasCaptions(in: sequence) }
    private var availableLanguages: [String] { SequenceCaptionSources.availableLanguages(in: sequence, context: modelContext) }

    /// Picker tags: the menu shows the film, the last folder, and "Other…".
    enum DestinationChoice: Hashable {
        case film
        case folder(URL)
        case choose
    }

    private var nextVersion: Int {
        (SequenceRenderService.renders(for: sequence, context: modelContext).map(\.versionNumber).max() ?? 0) + 1
    }

    private var canRender: Bool { options.video != nil || options.audio != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            Picker("", selection: $tab) {
                Text("Video").tag(Tab.video)
                Text("Captions").tag(Tab.captions)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .frame(maxWidth: .infinity)
            .padding(.top, 16)
            VStack(alignment: .leading, spacing: 12) {
                switch tab {
                case .video:
                    videoSettings
                case .captions:
                    CaptionRenderSection(options: $options, captions: $captions, style: $captionStyle,
                                         available: availableLanguages, hasCaptions: hasCaptions)
                }
                summary
            }
            .padding(20)
            Divider()
            footer
        }
        .frame(width: 500)
        .alert("Use the previous 3D render?", isPresented: Binding(
            get: { pendingSnapshot != nil }, set: { if !$0 { pendingSnapshot = nil } }
        ), presenting: pendingSnapshot) { snapshot in
            Button("Use Rendered Footage") { startRender(snapshot) }
            Button("Cancel", role: .cancel) {}
        } message: { snapshot in
            Text("The source or settings changed, a scene is missing, or the latest render failed. This export will use the last successful render for " + snapshot.outdated.joined(separator: ", ") + ".")
        }
        .alert("Unable to Render", isPresented: Binding(
            get: { preflightError != nil }, set: { if !$0 { preflightError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: { Text(preflightError ?? "") }
        .onAppear {
            // The caption clips are the authority: they are what the viewer
            // draws and what a render burns in. Only when they say nothing
            // beyond the transcript does the sheet fall back to the language
            // the caption editor is showing.
            let available = availableLanguages
            // "Separate File" used to be a delivery of its own; it is now the
            // Captions tab's file toggle, which can accompany any delivery.
            if options.captions == .sidecar {
                options.captions = .none
                captions.savesFiles = true
                captions.fileLanguages = captions.trackLanguages
            }
            if let chosen = SequenceCaptionSources.effectiveBurnInLanguages(in: sequence), chosen != [""] {
                captions.burnInLanguage = chosen.last ?? ""
                captions.burnInBilingual = chosen.count > 1
            } else if !language.isEmpty {
                // Plain caption clips follow the version being exported.
                captions.burnInLanguage = language
                captions.burnInBilingual = false
            } else if sequence.availableLanguages(in: modelContext).contains(where: { $0 != sequence.sourceLanguage }) {
                // The original was chosen over its translations.
                captions.burnInLanguage = ""
                captions.burnInBilingual = false
            } else if captions.burnInLanguage.isEmpty,
                      let displayed = SequenceCaptionSources.captionClips(in: sequence, context: modelContext).first?.project.displayedTranslationLanguage,
                      available.contains(displayed) {
                captions.burnInLanguage = displayed
                captions.burnInBilingual = true
            }
            captions = captions.narrowed(to: available)
            adoptedLanguages = captions.burnInLanguages
            didAdoptCaptions = true
        }
        .onChange(of: options.video) { _, _ in options = options.normalized }
        .onChange(of: options.container) { _, _ in options = options.normalized }
        .onChange(of: captionStyle) { _, style in applyCaptionStyle(style) }
        .onChange(of: captions.burnInLanguages) { _, languages in
            guard didAdoptCaptions else { return }
            if languages == adoptedLanguages { adoptedLanguages = nil; return }
            adoptedLanguages = nil
            applyCaptionLanguages(languages)
        }
        .onChange(of: destination) { old, new in
            guard new == .choose else { return }
            if let url = chooseFolder() {
                SequenceRenderDefaults.folder = url
                destination = .folder(url)
            } else {
                destination = old
            }
        }
    }

    @ViewBuilder
    private var videoSettings: some View {
        row("Video") {
            Picker("", selection: $options.video) {
                ForEach(TimelineExporter.VideoCodec.allCases, id: \.self) { codec in
                    Text(codec.displayName).tag(Optional(codec))
                }
                Divider()
                Text("None (Audio Only)").tag(Optional<TimelineExporter.VideoCodec>.none)
            }
        }
        row("Audio") {
            Picker("", selection: $options.audio) {
                ForEach(TimelineExporter.AudioCodec.allCases, id: \.self) { codec in
                    Text(codec.displayName).tag(Optional(codec))
                }
                Divider()
                Text("None (Silent)").tag(Optional<TimelineExporter.AudioCodec>.none)
            }
        }
        row("Resolution") {
            Picker("", selection: $options.resolution) {
                ForEach(TimelineExporter.Resolution.allCases, id: \.self) { res in
                    Text(resolutionLabel(res)).tag(res)
                }
            }
            .disabled(options.isAudioOnly)
        }
        row("Format") {
            Picker("", selection: $options.container) {
                ForEach(TimelineExporter.Container.choices(audioOnly: options.isAudioOnly), id: \.self) { container in
                    Text("\(container.displayName) (.\(container.fileExtension))").tag(container)
                }
            }
        }
        row("Save To") {
            Picker("", selection: $destination) {
                Label("This Film · Version \(nextVersion)", systemImage: "film.stack").tag(DestinationChoice.film)
                if case .folder(let url) = destination {
                    Label(url.lastPathComponent, systemImage: "folder").tag(DestinationChoice.folder(url))
                } else if let remembered = SequenceRenderDefaults.folder {
                    Label(remembered.lastPathComponent, systemImage: "folder").tag(DestinationChoice.folder(remembered))
                }
                Divider()
                Text("Other Folder…").tag(DestinationChoice.choose)
            }
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "film.stack").font(.title2).foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 2) {
                Text("Render Sequence").font(.headline)
                Text(sequence.name).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
        }
        .padding(20)
    }

    private func row<Content: View>(_ title: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .frame(width: 90, alignment: .leading)
                .foregroundStyle(.secondary)
            content()
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func resolutionLabel(_ res: TimelineExporter.Resolution) -> String {
        let size = res.size(for: sequence.timeline.size)
        return "\(res.displayName) (\(Int(size.width)) × \(Int(size.height)))"
    }

    /// Writes the sheet's style onto every caption clip, so the viewer behind
    /// the sheet and the burn-in agree. One undo step per change.
    /// The sheet's language rows edit the same per-clip choice the inspector
    /// does, so the viewer shows what the render will draw.
    private func applyCaptionLanguages(_ languages: [String]) {
        var timeline = sequence.timeline
        var changed = false
        for clip in timeline.allClips where clip.source.kind == .captions && clip.captions.languages != languages {
            try? TimelineEditor.update(&timeline, clipID: clip.id) {
                $0.captions = CaptionOptions(languages: languages, stripsPunctuation: $0.captions.stripsPunctuation)
            }
            changed = true
        }
        guard changed else { return }
        sequence.editTimeline(timeline, undoManager: undoManager, actionName: String(localized: "Change Caption Language"))
    }

    private func applyCaptionStyle(_ style: TextStyle) {
        var timeline = sequence.timeline
        var changed = false
        for clip in timeline.allClips where clip.source.kind == .captions && clip.text != style {
            try? TimelineEditor.update(&timeline, clipID: clip.id) { $0.text = style }
            changed = true
        }
        guard changed else { return }
        sequence.editTimeline(timeline, undoManager: undoManager, actionName: String(localized: "Change Caption Style"))
    }

    private var summary: some View {
        var parts: [String] = []
        if let size = options.outputSize(for: sequence.timeline.size) {
            parts.append("\(Int(size.width)) × \(Int(size.height)) @ \(sequence.fps) fps")
        }
        parts.append(Timecode.string(seconds: sequence.timeline.duration, fps: sequence.fps))
        parts.append(options.summary)
        if hasCaptions, let captionSummary = captions.summary(for: options.normalized.captions) {
            parts.append(captionSummary)
        }
        let location: String
        switch destination {
        case .folder(let url):
            let file = SequenceRenderService.unusedFileURL(in: url, name: sequence.name, ext: options.fileExtension)
            location = "Saved as \((file.path as NSString).abbreviatingWithTildeInPath), not kept as a film version."
        case .film, .choose:
            location = "Saved into the film as version \(nextVersion)."
        }
        return Text(parts.joined(separator: " · ") + ". " + location)
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.top, 4)
    }

    private var footer: some View {
        HStack {
            if let onBack { Button("Back", systemImage: "chevron.left", action: onBack) }
            Spacer()
            Button("Cancel", action: onCancel).keyboardShortcut(.cancelAction)
            Button("Render") {
                do {
                    let snapshot = try BlenderExportSnapshot(timeline: sequence.timeline, context: modelContext, language: language)
                    if snapshot.outdated.isEmpty { startRender(snapshot) }
                    else { pendingSnapshot = snapshot }
                } catch {
                    preflightError = error.localizedDescription
                }
            }
            .keyboardShortcut(.defaultAction)
            .buttonStyle(.borderedProminent)
            .disabled(!canRender)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private func startRender(_ snapshot: BlenderExportSnapshot) {
        SequenceRenderDefaults.options = options
        SequenceRenderDefaults.captions = captions
        let target: SequenceRenderDestination
        if case .folder(let url) = destination { target = .folder(url) } else { target = .film }
        onRender(options.normalized, captions, target, snapshot)
    }

    private func chooseFolder() -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        panel.message = "Choose a folder for the rendered file."
        panel.directoryURL = SequenceRenderDefaults.folder
            ?? FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first
        guard panel.runModal() == .OK else { return nil }
        return panel.url
    }
}

/// The last render choices, shared by every film.
enum SequenceRenderDefaults {
    private static let optionsKey = "sequenceRender.options"
    private static let captionsKey = "sequenceRender.captions"
    private static let folderKey = "sequenceRender.folder"

    /// Languages are remembered too; the sheet drops any the film lacks.
    static var captions: CaptionRenderRequest {
        get {
            guard let data = UserDefaults.standard.data(forKey: captionsKey),
                  let decoded = try? JSONDecoder().decode(CaptionRenderRequest.self, from: data) else {
                return CaptionRenderRequest()
            }
            return decoded
        }
        set {
            UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: captionsKey)
        }
    }

    static var options: TimelineExporter.Options {
        get {
            guard let data = UserDefaults.standard.data(forKey: optionsKey),
                  let decoded = try? JSONDecoder().decode(TimelineExporter.Options.self, from: data) else {
                return TimelineExporter.Options()
            }
            return decoded.normalized
        }
        set {
            UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: optionsKey)
        }
    }

    /// The last folder picked, if it still exists.
    static var folder: URL? {
        get {
            guard let path = UserDefaults.standard.string(forKey: folderKey) else { return nil }
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else { return nil }
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        set {
            UserDefaults.standard.set(newValue?.path, forKey: folderKey)
        }
    }
}

struct SequenceRenderProgressSheet: View {
    let sequenceName: String
    let progress: SequenceRenderProgress
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "film.stack").font(.title2).foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Rendering Sequence").font(.headline)
                    Text(sequenceName).font(.caption).foregroundStyle(.secondary)
                }
            }
            Text(progress.label).font(.subheadline.weight(.medium))
            if let fraction = progress.fraction {
                ProgressView(value: fraction)
            } else {
                ProgressView()
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: onCancel)
            }
        }
        .padding(20)
        .frame(width: 420)
    }
}
