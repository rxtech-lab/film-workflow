import AppKit
import Observation
import SwiftUI
import VideoEditorCore

/// One video being rendered, uploaded and published.
///
/// It belongs to the app, not to the sheet that started it, so closing the
/// sheet or going on editing does not interrupt it.
@MainActor
@Observable
final class PublishJob: Identifiable {
    enum Stage: Equatable {
        case rendering(SequenceRenderProgress)
        case uploading(Double)
        /// The server is passing the file on to the platform.
        case sending(Int)
        case processing
        case published
        case failed(String)
        case cancelled
    }

    let id = UUID()
    let documentID: UUID
    let title: String
    let platform: String
    let thumbnail: CGImage?
    fileprivate(set) var stage: Stage = .rendering(.exporting(0))
    fileprivate(set) var publication: Publication?
    /// The sheet is showing this job, so the overlay in the window stays away.
    var isShownInSheet = true

    // What it takes to try again without starting over.
    fileprivate let render: (@escaping @MainActor (SequenceRenderProgress) -> Void, URL) async throws -> URL
    fileprivate let describe: (SocialAPI.File, SocialAPI.File?) -> SocialAPI.NewPublication
    fileprivate let thumbnailData: Data?
    fileprivate let folder = FileStorage.temporaryFileURL(extension: "")
    fileprivate var movie: URL?
    fileprivate var hasStarted = false
    fileprivate var task: Task<Void, Never>?

    init(documentID: UUID, title: String, platform: String, thumbnail: CGImage?, thumbnailData: Data?,
         render: @escaping (@escaping @MainActor (SequenceRenderProgress) -> Void, URL) async throws -> URL,
         describe: @escaping (SocialAPI.File, SocialAPI.File?) -> SocialAPI.NewPublication) {
        self.documentID = documentID
        self.title = title
        self.platform = platform
        self.thumbnail = thumbnail
        self.thumbnailData = thumbnailData
        self.render = render
        self.describe = describe
    }

    var isFinished: Bool { stage == .published }
    var isRunning: Bool {
        switch stage {
        case .published, .failed, .cancelled: false
        default: true
        }
    }
    /// Once the server has the whole file, it finishes with or without this app.
    var isInServerHands: Bool {
        switch stage {
        case .sending, .processing: true
        default: false
        }
    }
    #if DEBUG
    func setStageForPreview(_ stage: Stage) { self.stage = stage }
    #endif
    var platformName: String { SocialPlatform.name(for: platform) }

    var statusText: String {
        switch stage {
        case .rendering(let progress): progress.label
        case .uploading(let fraction): String(localized: "Uploading… \(fraction.formatted(.percent.precision(.fractionLength(0))))")
        case .sending(let percent): String(localized: "Sending to \(platformName)… \(percent)%")
        case .processing: String(localized: "\(platformName) is processing the video…")
        case .published: String(localized: "Published to \(platformName)")
        case .failed(let message): message
        case .cancelled: String(localized: "Cancelled")
        }
    }

    /// Progress through the whole job, or nil where there is nothing to measure.
    var fraction: Double? {
        switch stage {
        case .rendering(let progress): progress.fraction.map { $0 * 0.4 }
        case .uploading(let fraction): 0.4 + fraction * 0.3
        case .sending(let percent): 0.7 + Double(percent) / 100 * 0.25
        case .published: 1
        case .processing, .failed, .cancelled: nil
        }
    }
}

@MainActor
@Observable
final class PublishCoordinator {
    static let shared = PublishCoordinator()
    private(set) var jobs: [PublishJob] = []
    @ObservationIgnored private let api: SocialAPI
    @ObservationIgnored private let upload: (URL, SocialAPI.Upload, @escaping @MainActor @Sendable (Double) -> Void) async throws -> Void
    @ObservationIgnored private let pollInterval: Duration

    init(api: SocialAPI = .shared, pollInterval: Duration = .seconds(5),
         upload: @escaping (URL, SocialAPI.Upload, @escaping @MainActor @Sendable (Double) -> Void) async throws -> Void = { try await SocialAPI.upload($0, to: $1, onProgress: $2) }) {
        self.api = api
        self.pollInterval = pollInterval
        self.upload = upload
    }

    func jobs(for documentID: UUID) -> [PublishJob] { jobs.filter { $0.documentID == documentID } }

    func start(_ draft: PublishDraft, snapshot: BlenderExportSnapshot) -> PublishJob {
        let document = draft.document, sequence = draft.sequence, language = draft.language, account = draft.account
        let outline = draft.outline, duration = draft.duration
        let fields = draft.values.compactMapValues { value -> PublishValue? in
            if case .text(let text) = value { return .text(text.trimmingCharacters(in: .whitespacesAndNewlines)) }
            return value
        }
        let job = PublishJob(documentID: document.id, title: draft.title, platform: account.platform, thumbnail: draft.studio?.image,
                             thumbnailData: (try? draft.studio?.jpeg()) ?? nil) { onProgress, folder in
            // H.264 and AAC at the sequence's own size, with captions drawn in
            // where the sequence has them: what every platform accepts.
            let output = try await SequenceRenderService.render(sequence: sequence, language: language, document: document,
                                                                options: TimelineExporter.Options(), destination: .folder(folder),
                                                                blenderSnapshot: snapshot, onProgress: onProgress)
            return output.url
        } describe: { video, thumbnail in
            SocialAPI.NewPublication(accountId: account.id, fields: fields, language: language.isEmpty ? (sequence.sourceLanguage.isEmpty ? nil : sequence.sourceLanguage) : language,
                                     filmId: document.id.uuidString, filmTitle: document.displayName, sequenceId: sequence.id.uuidString,
                                     sequenceName: sequence.name, outline: outline, durationSeconds: duration, video: video, thumbnail: thumbnail)
        }
        enqueue(job)
        return job
    }

    func enqueue(_ job: PublishJob) {
        jobs.append(job)
        run(job)
    }

    func retry(_ job: PublishJob) {
        guard !job.isRunning else { return }
        run(job)
    }

    func cancel(_ job: PublishJob) {
        guard job.isRunning, !job.isInServerHands else { return }
        job.task?.cancel()
        job.stage = .cancelled
        if let id = job.publication?.id, !job.hasStarted { Task { try? await api.remove(id) } }
    }

    /// Takes it off the list. A running job goes on; a finished one is forgotten.
    func dismiss(_ job: PublishJob) {
        guard !job.isRunning else { return }
        try? FileManager.default.removeItem(at: job.folder)
        jobs.removeAll { $0.id == job.id }
    }

    /// Picks up from the last thing that worked: a finished render is not
    /// repeated because an upload failed.
    private func run(_ job: PublishJob) {
        job.stage = job.movie == nil ? .rendering(.exporting(0)) : .uploading(0)
        job.task = Task {
            do {
                if !job.hasStarted {
                    let movie = try await rendered(job)
                    try await uploaded(job, movie: movie)
                } else if let id = job.publication?.id, job.publication?.canRetry == true {
                    job.publication = try await api.start(id)
                }
                try await followed(job)
            } catch {
                guard !Task.isCancelled else { return }
                job.stage = .failed(error.localizedDescription)
            }
        }
    }

    private func rendered(_ job: PublishJob) async throws -> URL {
        if let movie = job.movie, FileManager.default.fileExists(atPath: movie.path) { return movie }
        try FileManager.default.createDirectory(at: job.folder, withIntermediateDirectories: true)
        let movie = try await job.render({ progress in if job.isRunning { job.stage = .rendering(progress) } }, job.folder)
        try Task.checkCancellation()
        job.movie = movie
        return movie
    }

    private func uploaded(_ job: PublishJob, movie: URL) async throws {
        job.stage = .uploading(0)
        // An earlier attempt's upload address may have expired.
        if let stale = job.publication?.id { job.publication = nil; try? await api.remove(stale) }
        let size = (try movie.resourceValues(forKeys: [.fileSizeKey])).fileSize ?? 0
        let thumbnail = job.thumbnailData.map { SocialAPI.File(contentType: "image/jpeg", sizeBytes: $0.count) }
        let created = try await api.create(job.describe(.init(contentType: "video/mp4", sizeBytes: size), thumbnail))
        job.publication = created.publication
        if let data = job.thumbnailData, let target = created.uploads.thumbnail {
            let file = job.folder.appendingPathComponent("thumbnail.jpg")
            try data.write(to: file)
            try await upload(file, target) { _ in }
        }
        try await upload(movie, created.uploads.video) { fraction in
            if case .uploading = job.stage { job.stage = .uploading(fraction) }
        }
        try Task.checkCancellation()
        job.publication = try await api.start(created.publication.id)
        job.hasStarted = true
        // The server has it now; a long render is a lot of disk to keep.
        try? FileManager.default.removeItem(at: job.folder)
        job.movie = nil
    }

    private func followed(_ job: PublishJob) async throws {
        var misses = 0
        while let publication = job.publication {
            switch publication.status {
            case .published:
                job.stage = .published
                AnalyticsStore.shared.insert(publication)
                return
            case .failed, .removed:
                job.stage = .failed(publication.error?.message ?? String(localized: "The video could not be published."))
                return
            case .processing: job.stage = .processing
            case .awaitingUpload, .transferring, .unknown: job.stage = .sending(publication.progressPercent)
            }
            try await Task.sleep(for: pollInterval)
            do {
                job.publication = try await api.detail(publication.id).publication
                misses = 0
            } catch is CancellationError { throw CancellationError() }
            catch {
                // The server carries on without us, so a dropped connection is not a failure.
                misses += 1
                if misses >= 12 { throw error }
            }
        }
    }
}

// MARK: - Views

/// The last page of the publish sheet: progress, then the result.
struct PublishJobView: View {
    let job: PublishJob
    let close: () -> Void
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(spacing: 20) {
            Spacer()
            picture
            message
            Spacer()
            buttons
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { job.isShownInSheet = true }
        .onDisappear {
            job.isShownInSheet = false
            // Its result has been seen here; the overlay has nothing to add.
            if job.stage == .published || job.stage == .cancelled { PublishCoordinator.shared.dismiss(job) }
        }
    }

    private var picture: some View {
        Group {
            if let image = job.thumbnail {
                Image(decorative: image, scale: 1).resizable().scaledToFill()
            } else {
                Image(systemName: SocialPlatform.symbol(for: job.platform)).font(.system(size: 40)).foregroundStyle(.secondary)
            }
        }
        .frame(width: 320, height: 180)
        .background(.quaternary.opacity(0.4))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(alignment: .bottomTrailing) {
            if job.isFinished {
                Image(systemName: "checkmark.circle.fill").font(.system(size: 34)).symbolRenderingMode(.palette)
                    .foregroundStyle(.white, ReportStyle.good).offset(x: 12, y: 12).transition(.scale)
            }
        }
        .animation(.bouncy, value: job.isFinished)
    }

    @ViewBuilder
    private var message: some View {
        VStack(spacing: 10) {
            Text(job.title).font(.title3.weight(.semibold)).multilineTextAlignment(.center).lineLimit(2)
            switch job.stage {
            case .published:
                Text("Your video is on \(job.platformName).").foregroundStyle(.secondary)
                if job.publication?.isMorePrivateThanAsked == true { PrivateNotice(platform: job.platformName) }
                if let warning = job.publication?.warning { Label(warning, systemImage: "info.circle").font(.callout).foregroundStyle(.secondary) }
                Text("Analytics follows its views and likes, and explains what worked.").font(.callout).foregroundStyle(.secondary)
            case .failed(let error):
                Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red).multilineTextAlignment(.center)
            case .cancelled:
                Text("Publishing was cancelled.").foregroundStyle(.secondary)
            default:
                if let fraction = job.fraction { ProgressView(value: fraction).frame(width: 320) } else { ProgressView().controlSize(.small) }
                Text(job.statusText).foregroundStyle(.secondary).monospacedDigit()
                if job.isInServerHands {
                    Text("You can quit FlowcyCut now. The rest happens on the server.").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: 520)
    }

    private var buttons: some View {
        HStack(spacing: 10) {
            switch job.stage {
            case .published:
                Button("Done", action: close).keyboardShortcut(.cancelAction)
                if let url = job.publication?.remoteUrl.flatMap(URL.init(string:)) {
                    Button("Open on \(job.platformName)") { openURL(url) }
                }
                Button("Open Analytics", systemImage: "chart.line.uptrend.xyaxis") {
                    AnalyticsStore.shared.show(job.publication?.id)
                    openWindow(id: AnalyticsWindowID.value)
                    close()
                }
                .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("publish.openAnalytics")
            case .failed:
                Button("Close", action: close).keyboardShortcut(.cancelAction)
                Button("Try Again") { PublishCoordinator.shared.retry(job) }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            case .cancelled:
                Button("Close", action: close).keyboardShortcut(.defaultAction)
            default:
                if !job.isInServerHands { Button("Cancel Publishing", role: .destructive) { PublishCoordinator.shared.cancel(job) } }
                Button("Continue in Background", action: close).buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }
        }
        .controlSize(.large)
    }
}

/// Uploads through an app YouTube has not reviewed are locked to private.
struct PrivateNotice: View {
    let platform: String
    var body: some View {
        Label("\(platform) made this video private. Change its visibility in \(platform)’s own settings; nobody else can watch it until then.",
              systemImage: "lock.fill")
            .font(.callout)
            .padding(10)
            .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Jobs that carry on after the sheet is closed.
struct PublishStatusOverlay: View {
    let documentID: UUID
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let jobs = PublishCoordinator.shared.jobs(for: documentID).filter { !$0.isShownInSheet }
        if !jobs.isEmpty {
            VStack(spacing: 8) { ForEach(jobs) { card($0) } }.padding(16)
        }
    }

    private func card(_ job: PublishJob) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: icon(job)).foregroundStyle(tint(job))
                VStack(alignment: .leading, spacing: 2) {
                    Text(job.title).font(.callout.weight(.semibold)).lineLimit(1)
                    Text(job.statusText).font(.caption).foregroundStyle(.secondary).lineLimit(3)
                }
                Spacer(minLength: 8)
                if !job.isRunning {
                    Button("Dismiss", systemImage: "xmark") { PublishCoordinator.shared.dismiss(job) }.labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
                } else if !job.isInServerHands {
                    Button("Cancel", systemImage: "xmark") { PublishCoordinator.shared.cancel(job) }.labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
                        .help("Cancel publishing")
                }
            }
            if job.isRunning {
                if let fraction = job.fraction { ProgressView(value: fraction) } else { ProgressView().progressViewStyle(.linear) }
            } else if job.isFinished {
                Button("Open Analytics") {
                    AnalyticsStore.shared.show(job.publication?.id)
                    openWindow(id: AnalyticsWindowID.value)
                    PublishCoordinator.shared.dismiss(job)
                }
            } else if case .failed = job.stage {
                Button("Try Again") { PublishCoordinator.shared.retry(job) }
            }
        }
        .padding(12)
        .frame(width: 320)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(.separator) }
        .shadow(color: .black.opacity(0.15), radius: 10, y: 4)
    }

    private func icon(_ job: PublishJob) -> String {
        switch job.stage {
        case .published: "checkmark.circle.fill"
        case .failed: "exclamationmark.triangle.fill"
        case .cancelled: "xmark.circle"
        default: "paperplane.fill"
        }
    }

    private func tint(_ job: PublishJob) -> Color {
        switch job.stage {
        case .published: ReportStyle.good
        case .failed: .red
        case .cancelled: .secondary
        default: .accentColor
        }
    }
}
