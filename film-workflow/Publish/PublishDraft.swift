import Observation
import SwiftData
import SwiftUI
import VideoEditorCore

/// Everything about one video on its way to one channel, until it is sent.
@MainActor
@Observable
final class PublishDraft {
    let document: ProjectDocument
    let sequence: SequenceProject
    /// Empty for the original.
    let language: String
    let account: SocialAccount
    let duration: TimeInterval
    let source: LibPreviewSource?
    let outline: String
    @ObservationIgnored private let api: SocialAPI
    @ObservationIgnored private let modelContext: ModelContext

    private(set) var schema: PublishFormSchema?
    private(set) var loadError: String?
    var values: [String: PublishValue] = [:] {
        didSet { if values != oldValue { reviewIsStale = review != nil } }
    }
    /// Problems are shown once Continue has been tried, not while typing a first title.
    private(set) var showsProblems = false
    private(set) var studio: ThumbnailStudio?
    private var past: String?

    /// What each generated field said before, for one step back.
    private(set) var replaced: [String: PublishValue?] = [:]
    private(set) var status: String?
    var error: String?
    @ObservationIgnored private var work: Task<Void, Never>?

    private(set) var review: ReportContent?
    private(set) var reviewIsStale = false
    private(set) var reviewError: String?
    private(set) var isReviewing = false
    @ObservationIgnored private var reviewWork: Task<Void, Never>?

    /// Held while the person decides about older 3D renders.
    var pendingSnapshot: BlenderExportSnapshot?
    @ObservationIgnored private var proceed: ((BlenderExportSnapshot) -> Void)?

    init(document: ProjectDocument, sequence: SequenceProject, language: String, account: SocialAccount,
         source: LibPreviewSource?, context: ModelContext, api: SocialAPI = .shared) {
        self.document = document
        self.sequence = sequence
        self.language = language
        self.account = account
        self.source = source
        self.api = api
        modelContext = context
        duration = sequence.timeline.duration
        outline = VideoOutline.text(for: sequence, language: language, filmName: document.displayName, context: context)
    }

    /// Answers already given for another channel.
    func adopt(_ other: PublishDraft) {
        values = other.values
        studio = other.studio
        schema = other.schema
        past = other.past
    }

    var isBusy: Bool { status != nil || studio?.isWorking == true }
    var problems: [String: String] { schema?.problems(in: values) ?? [:] }
    var canReview: Bool { schema != nil && !isBusy }
    var isPublishable: Bool { schema != nil && !isBusy && problems.isEmpty }
    var title: String { values["title"]?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" }

    /// What the video is spoken or written in, for the writing models.
    var languageName: String? {
        let code = language.isEmpty ? sequence.sourceLanguage : language
        return code.isEmpty ? nil : Locale(identifier: "en").localizedString(forIdentifier: code) ?? code
    }

    func load() async {
        guard schema == nil else { return }
        loadError = nil
        do {
            let form = try await api.form(for: account.platform)
            values = form.defaults.merging(values) { $1 }
            if let spec = form.properties.values.compactMap(\.image).first, studio == nil {
                studio = ThumbnailStudio(source: source, duration: duration, spec: spec)
            }
            schema = form
        } catch is CancellationError {
        } catch { loadError = error.localizedDescription }
    }

    func validate() -> Bool {
        showsProblems = true
        return problems.isEmpty
    }

    /// Past results help but are never required: a new channel has none, and
    /// being offline should not stop anyone writing a title.
    func context() async -> PublishContext {
        if past == nil { past = try? await PastPerformance.load(api) }
        return PublishContext(outline: outline, languageName: languageName, values: values, past: past ?? "")
    }

    // MARK: - Filling in

    /// Fields a model may write: not the ones that are the publisher's own
    /// statement, such as who can see the video or whether it is for children.
    var writableFields: [String] { schema?.fields.filter { $0.schema.generate == "text" }.map(\.id) ?? [] }

    func generate(_ ids: [String], choice: AIChoice, wish: String) {
        guard let schema, status == nil else { return }
        status = ids.count == 1
            ? String(localized: "Writing: \(schema.properties[ids[0]]?.title ?? "")…")
            : String(localized: "Filling in the details…")
        work = Task {
            defer { status = nil }
            do {
                let filled = try await PublishAutofill.fill(ids, schema: schema, context: await context(), wish: wish, choice: choice)
                try Task.checkCancellation()
                for (id, value) in filled where values[id] != value {
                    replaced[id] = .some(values[id])
                    values[id] = value
                }
            } catch is CancellationError {
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }

    /// Every field a model may write, and a frame for the thumbnail when there is none yet.
    func generateAll(choice: AIChoice, wish: String) {
        generate(writableFields, choice: choice, wish: wish)
        guard let studio, studio.image == nil else { return }
        Task { studio.useBestFrame(choice, context: await context()) }
    }

    func restore(_ id: String) {
        guard let previous = replaced.removeValue(forKey: id) else { return }
        values[id] = previous
    }

    /// Typing over a generated answer makes it the person's own.
    func edit(_ id: String, _ value: PublishValue) {
        replaced[id] = nil
        values[id] = value
    }

    func cancelWork() {
        work?.cancel()
        studio?.cancel()
    }

    // MARK: - Review

    func startReview(_ choice: AIChoice) {
        reviewWork?.cancel()
        reviewError = nil
        isReviewing = true
        reviewWork = Task {
            do {
                var images: [URL] = []
                let folder = FileStorage.temporaryFileURL(extension: "")
                defer { try? FileManager.default.removeItem(at: folder) }
                if PublishAI.seesImages(choice), let source {
                    let stills = await SequenceStills.sample(source, duration: duration, count: 8, size: CGSize(width: 640, height: 640))
                    images = try SequenceStills.write(stills, to: folder)
                }
                let result = try await ReportWriter.review(await context(), images: images, choice: choice)
                try Task.checkCancellation()
                review = result
                reviewIsStale = false
                isReviewing = false
            } catch {
                // A newer review has taken over the page.
                guard !Task.isCancelled else { return }
                reviewError = error.localizedDescription
                isReviewing = false
            }
        }
    }

    func stopReview() {
        reviewWork?.cancel()
        isReviewing = false
    }

    /// What the AI director is asked to do with this review.
    var improvementInstruction: String? {
        guard let review else { return nil }
        return """
            Improve the sequence “\(sequence.name)” (sequence_id \(sequence.id.uuidString)) so it does better when it is published on \
            \(SocialPlatform.name(for: account.platform)).\(language.isEmpty ? "" : " The version being published is \(language).")

            A review of the current cut, based on it and on earlier videos’ results:
            \(PastPerformance.describe(review))

            Read the reports on past videos first, then the timeline. Make the changes that are clearly supported, keep the film’s \
            meaning, and finish by listing what you changed and why.
            """
    }

    // MARK: - Sending

    /// Stops to ask when a 3D clip would go out with an older render.
    func prepareToPublish(_ go: @escaping (BlenderExportSnapshot) -> Void) {
        do {
            let snapshot = try BlenderExportSnapshot(timeline: sequence.timeline, context: modelContext, language: language)
            if snapshot.outdated.isEmpty { go(snapshot) } else { proceed = go; pendingSnapshot = snapshot }
        } catch { self.error = error.localizedDescription }
    }

    func confirmSnapshot(_ snapshot: BlenderExportSnapshot) {
        proceed?(snapshot)
        proceed = nil
    }
}
