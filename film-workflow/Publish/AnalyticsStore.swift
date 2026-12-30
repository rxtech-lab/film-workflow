import Foundation
import Observation

nonisolated enum AnalyticsWindowID {
    static let value = "analytics"
}

/// Published videos, their numbers and their reports, as the analytics window shows them.
@MainActor
@Observable
final class AnalyticsStore {
    static let shared = AnalyticsStore()

    enum Selection: Hashable {
        case overview
        case video(String)
    }

    enum Period: Int, CaseIterable, Identifiable {
        case week = 7, month = 30, quarter = 90, all = 0
        var id: Int { rawValue }
    }

    var selection: Selection? = .overview
    var platform: String?
    var language: String?
    var period: Period = .month
    var search = ""

    private(set) var publications: [Publication]?
    private(set) var general: PerformanceReport?
    private(set) var reports: [String: PerformanceReport] = [:]
    private(set) var details: [String: PublicationDetail] = [:]
    private(set) var status: String?
    private(set) var loadError: String?
    private(set) var needsSignIn = false
    /// A channel whose access has ended: its numbers no longer move.
    private(set) var needsReconnect = false
    var error: String?

    /// Whether new numbers rewrite reports that already exist. It uses the last
    /// picked model, so it never starts before a report has been asked for once.
    var updatesReports: Bool {
        didSet { defaults.set(updatesReports, forKey: Self.updatesKey) }
    }
    private static let updatesKey = "analytics.updatesReports"
    /// Rewriting every old report after each refresh would mostly repeat them.
    static let updatesPerRefresh = 5

    @ObservationIgnored let api: SocialAPI
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var work: Task<Void, Never>?
    /// Writes a report. Replaced in tests, which must not reach a model.
    @ObservationIgnored var write: (PublicationDetail, [Publication], AIChoice) async throws -> ReportContent = {
        try await ReportWriter.video($0, others: $1, choice: $2)
    }

    init(api: SocialAPI = .shared, defaults: UserDefaults = .standard) {
        self.api = api
        self.defaults = defaults
        updatesReports = defaults.object(forKey: Self.updatesKey) as? Bool ?? true
    }

    // MARK: - What is shown

    var isWorking: Bool { status != nil }
    var platforms: [String] { Set((publications ?? []).map(\.platform)).sorted() }
    var languages: [String] { Set((publications ?? []).compactMap(\.language)).sorted() }

    /// Newest first, narrowed by the filters.
    var visible: [Publication] {
        let since = period == .all ? Date.distantPast : Date().addingTimeInterval(-Double(period.rawValue) * 86_400)
        return (publications ?? []).filter { video in
            video.status != .removed
                && (platform == nil || video.platform == platform)
                && (language == nil || video.language == language)
                && (video.publishedAt ?? video.createdAt) >= since
                && (search.isEmpty || video.title.localizedCaseInsensitiveContains(search))
        }
        .sorted { ($0.publishedAt ?? $0.createdAt) > ($1.publishedAt ?? $1.createdAt) }
    }

    func video(_ id: String) -> Publication? { publications?.first { $0.id == id } }

    /// Opens the window on one video, even one the filters would hide.
    func show(_ id: String?) {
        guard let id else { selection = .overview; return }
        platform = nil; language = nil; search = ""; period = .all
        selection = .video(id)
    }

    /// A video that was just published, before the next fetch lists it.
    func insert(_ publication: Publication) {
        guard publications != nil else { return }
        publications?.removeAll { $0.id == publication.id }
        publications?.append(publication)
    }

    // MARK: - Fetching

    func load() async {
        loadError = nil
        do {
            async let videos = api.publications()
            async let written = api.reports()
            let (list, all) = (try await videos, try await written)
            publications = list
            general = all.general
            reports = Dictionary(all.videos.compactMap { report in report.publicationId.map { ($0, report) } }, uniquingKeysWith: { $1 })
            needsSignIn = false
        } catch is CancellationError {
        } catch {
            switch error as? BackendError {
            case .notSignedIn?, .unauthorized?: needsSignIn = true
            default: break
            }
            if publications == nil { loadError = error.localizedDescription } else { self.error = error.localizedDescription }
        }
    }

    func loadDetail(_ id: String) async {
        do {
            let detail = try await api.detail(id)
            details[id] = detail
            reports[id] = detail.report
            if let index = publications?.firstIndex(where: { $0.id == id }) { publications?[index] = detail.publication }
        } catch is CancellationError {
        } catch { self.error = error.localizedDescription }
    }

    /// Asks the platforms for new numbers, then brings reports up to date.
    func refresh() {
        run(String(localized: "Fetching the latest numbers…")) { [self] in
            let result = try await api.sync()
            needsReconnect = result.needsReconnect
            await load()
            if case .video(let id)? = selection { await loadDetail(id) }
            if result.failed > 0 { error = String(localized: "Some videos could not be updated. Their last numbers are still shown.") }
            try await updateReports()
        }
    }

    func remove(_ id: String) {
        run(String(localized: "Removing…")) { [self] in
            try await api.remove(id)
            publications?.removeAll { $0.id == id }
            details[id] = nil; reports[id] = nil
            if selection == .video(id) { selection = .overview }
        }
    }

    // MARK: - Reports

    func writeReport(for id: String, choice: AIChoice) {
        run(reports[id] == nil ? String(localized: "Writing the report…") : String(localized: "Updating the report…")) { [self] in
            try await report(on: id, choice: choice)
        }
    }

    func writeGeneralReport(choice: AIChoice) {
        run(String(localized: "Writing the general report…")) { [self] in
            let all = publications ?? []
            let content = try await ReportWriter.general(publications: all, reports: SocialAPI.Reports(general: general, videos: Array(reports.values)), choice: choice)
            try Task.checkCancellation()
            general = try await api.saveReport(content, publicationID: nil, model: PublishAI.label(for: choice),
                                               metricsThrough: all.compactMap { $0.metrics?.capturedAt }.max())
        }
    }

    private func report(on id: String, choice: AIChoice) async throws {
        let detail = try await api.detail(id)
        details[id] = detail
        let content = try await write(detail, publications ?? [], choice)
        try Task.checkCancellation()
        let saved = try await api.saveReport(content, publicationID: id, model: PublishAI.label(for: choice), metricsThrough: detail.metrics.last?.capturedAt)
        reports[id] = saved
        details[id]?.report = saved
        if let index = publications?.firstIndex(where: { $0.id == id }) { publications?[index].reportOutdated = false }
    }

    /// Rewrites existing reports whose numbers have really moved since.
    private func updateReports() async throws {
        guard updatesReports, let choice = AIChoiceMemory.text.last else { return }
        let outdated = (publications ?? []).filter { $0.reportOutdated && reports[$0.id] != nil }
            .sorted { ($0.publishedAt ?? .distantPast) > ($1.publishedAt ?? .distantPast) }.prefix(Self.updatesPerRefresh)
        for video in outdated {
            try Task.checkCancellation()
            let detail = try await api.detail(video.id)
            guard Self.hasMoved(detail, since: reports[video.id]?.metricsThrough) else { continue }
            status = String(localized: "Updating the report on “\(video.title)”…")
            try await report(on: video.id, choice: choice)
        }
    }

    /// Whether any number differs from the reading the report was written from.
    static func hasMoved(_ detail: PublicationDetail, since: Date?) -> Bool {
        guard let latest = detail.metrics.last else { return false }
        guard let since, let then = detail.metrics.last(where: { $0.capturedAt <= since.addingTimeInterval(1) }) else { return true }
        return PastPerformance.numbers(latest) != PastPerformance.numbers(then)
    }

    func cancel() {
        work?.cancel()
        status = nil
    }

    private func run(_ message: String, _ operation: @escaping @MainActor () async throws -> Void) {
        guard status == nil else { return }
        status = message
        work = Task {
            do { try await operation() }
            catch is CancellationError {}
            catch { if !Task.isCancelled { self.error = error.localizedDescription } }
            if !Task.isCancelled { status = nil }
        }
    }
}
