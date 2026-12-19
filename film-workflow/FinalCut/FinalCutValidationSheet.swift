#if FINAL_CUT_VALIDATION
import AppKit
import FilmStudioClipKit
import SwiftUI

@MainActor
struct FinalCutValidationSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var task: Task<Void, Never>?
    @State private var stage = ""
    @State private var fraction = 0.0
    @State private var completed: ValidationRun?
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Label("Publish to Final Cut Pro", systemImage: "film.stack").font(.title2.bold())
            Text("Two test clips  ·  1280 × 720  ·  30 fps  ·  4 seconds each")
                .foregroundStyle(.secondary)
            VStack(spacing: 14) {
                ForEach(ValidationRun.Clip.allCases, id: \.self) { clip in
                    HStack(spacing: 12) {
                        Image(systemName: clip.transparent ? "square.grid.3x3.fill" : "waveform")
                            .font(.title2).frame(width: 34).foregroundStyle(.cyan)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(clip.rawValue).font(.headline)
                            Text(clip.transparent ? "Transparent title, shadow and fade" : "Frame counter, flashes and 1 kHz tone")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(clip.format).font(.callout)
                    }
                    if !clip.transparent { Divider() }
                }
            }
            .padding(16)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 12))
            Text("Each run saves a new version in Movies/Film Studio/Final Cut Pro Validation. Previous movies stay in place.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            HStack {
                if let completed {
                    Button("Reveal in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting(ValidationRun.Clip.allCases.map(completed.movie))
                    }
                    Spacer()
                    Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
                } else {
                    Spacer()
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button(failure == nil ? "Publish Test Clips" : "Retry") { start() }
                        .keyboardShortcut(.defaultAction)
                }
            }
            .disabled(task != nil)
        }
        .padding(24)
        .frame(width: 510, height: 400, alignment: .topLeading)
        .overlay {
            if task != nil {
                VStack(spacing: 14) {
                    Text(stage).fontWeight(.medium)
                    ProgressView(value: fraction).frame(width: 270)
                    Text(fraction, format: .percent.precision(.fractionLength(0))).monospacedDigit()
                    Button("Cancel") { task?.cancel() }.keyboardShortcut(.cancelAction)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity).background(.regularMaterial)
            } else if let completed {
                Label("Version \(completed.revision) ready in Film Studio", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green).frame(maxHeight: .infinity, alignment: .bottom).padding(.bottom, 72)
            }
        }
        .interactiveDismissDisabled(task != nil)
        .onDisappear { task?.cancel() }
        .alert("Couldn’t publish the test clips", isPresented: Binding(
            get: { failure != nil }, set: { if !$0 { failure = nil } }
        )) {
            Button("Close", role: .cancel) {}
            Button("Retry") { start() }
        } message: { Text(failure ?? "") }
    }

    private func start() {
        guard task == nil else { return }
        failure = nil
        stage = "Preparing movies…"
        fraction = 0
        task = Task {
            defer { task = nil }
            do {
                completed = try await FinalCutValidationPublisher.publish { message, value in
                    if task != nil, value >= fraction {
                        stage = message
                        fraction = value
                    }
                }
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
        }
    }
}

@MainActor
enum FinalCutValidationPublisher {
    static func publish(progress: @escaping @MainActor @Sendable (String, Double) -> Void) async throws -> ValidationRun {
        let library = try ValidationLibrary.shared()
        let revision = (try library.runs().map(\.revision).max() ?? 0) + 1
        let movies = try FileManager.default.url(for: .moviesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let root = movies.appending(path: "Film Studio/Final Cut Pro Validation", directoryHint: .isDirectory)
        let id = UUID()
        let staging = root.appending(path: ".publishing-\(id)", directoryHint: .isDirectory)
        let final = root.appending(path: "v\(revision)-\(id)", directoryHint: .isDirectory)
        let run = ValidationRun(id: id, revision: revision, directory: final)
        let fm = FileManager.default
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        var owned: URL? = staging
        defer { if let owned { try? fm.removeItem(at: owned) } }

        var metadata: [ValidationRun.Clip: MovieMetadata] = [:]
        for (index, clip) in ValidationRun.Clip.allCases.enumerated() {
            try Task.checkCancellation()
            let url = staging.appending(path: run.movie(clip).lastPathComponent)
            let base = Double(index) * 0.48
            try await FinalCutFixtures.render(transparent: clip.transparent, revision: revision, to: url) { value in
                Task { @MainActor in progress("Rendering \(clip.rawValue)…", base + 0.43 * value) }
            }
            progress("Validating \(clip.rawValue)…", base + 0.45)
            let movie = try await PublishedMovieValidator.inspect(url)
            try clip.verify(movie)
            metadata[clip] = movie
        }

        try Task.checkCancellation()
        progress("Saving movies and FCPXML…", 0.97)
        try fm.moveItem(at: staging, to: final)
        owned = final
        for (clip, movie) in metadata {
            try FCPXMLWriter.write(url: run.movie(clip), name: run.name(clip), metadata: movie,
                                   to: final.appending(path: run.name(clip)).appendingPathExtension("fcpxml"))
        }
        try Task.checkCancellation()
        try library.commit(run)
        owned = nil
        DistributedNotificationCenter.default().postNotificationName(
            ValidationLibrary.didPublish, object: nil, userInfo: nil, deliverImmediately: true
        )
        return run
    }
}
#endif
