import SwiftUI
import UniformTypeIdentifiers

/// Every published video, how it is doing and why.
struct AnalyticsWindowView: View {
    @Bindable var store: AnalyticsStore
    @State private var removing: Publication?

    init(store: AnalyticsStore? = nil) { self.store = store ?? .shared }

    var body: some View {
        Group {
            if store.publications != nil {
                NavigationSplitView {
                    list.navigationSplitViewColumnWidth(min: 270, ideal: 310, max: 420)
                } detail: { detail }
                .toolbar { toolbar }
                .searchable(text: $store.search, placement: .sidebar, prompt: Text("Search videos"))
            } else if store.needsSignIn {
                SignInNeeded { await store.load() }
            } else if let error = store.loadError {
                PublishLoadError(message: error) { Task { await store.load() } }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 880, minHeight: 560)
        .statusOverlay(store.status, cancel: store.cancel)
        .task { await store.load() }
        .alert("Something went wrong", isPresented: Binding(get: { store.error != nil }, set: { if !$0 { store.error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(store.error ?? "") }
        .confirmationDialog("Remove “\(removing?.title ?? "")” from Analytics?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            titleVisibility: .visible, presenting: removing) { video in
            Button("Remove", role: .destructive) { store.remove(video.id) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in Text("Its numbers and report are deleted. The video itself stays online.") }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItemGroup {
            if store.platforms.count > 1 {
                Picker("Platform", selection: $store.platform) {
                    Text("All Platforms").tag(String?.none)
                    ForEach(store.platforms, id: \.self) { Text(SocialPlatform.name(for: $0)).tag(Optional($0)) }
                }
            }
            if store.languages.count > 1 {
                Picker("Language", selection: $store.language) {
                    Text("All Languages").tag(String?.none)
                    ForEach(store.languages, id: \.self) { Text(CaptionTranslationAvailability.displayName($0)).tag(Optional($0)) }
                }
            }
            Picker("Period", selection: $store.period) {
                Text("Last 7 Days").tag(AnalyticsStore.Period.week)
                Text("Last 30 Days").tag(AnalyticsStore.Period.month)
                Text("Last 90 Days").tag(AnalyticsStore.Period.quarter)
                Text("All Time").tag(AnalyticsStore.Period.all)
            }
            Button("Refresh", systemImage: "arrow.clockwise") { store.refresh() }
                .disabled(store.isWorking).keyboardShortcut("r").help("Fetch the latest numbers")
            Menu("Options", systemImage: "ellipsis.circle") {
                Toggle("Update Reports with New Numbers", isOn: $store.updatesReports)
            }
        }
    }

    private var list: some View {
        List(selection: $store.selection) {
            Label("Overview", systemImage: "chart.bar.xaxis").tag(AnalyticsStore.Selection.overview)
            Section("Published") {
                if store.visible.isEmpty { Text("No videos match.").foregroundStyle(.secondary) }
                ForEach(store.visible) { video in
                    row(video).tag(AnalyticsStore.Selection.video(video.id))
                        .contextMenu { Button("Remove from Analytics…", role: .destructive) { removing = video } }
                }
            }
        }
    }

    private func row(_ video: Publication) -> some View {
        HStack(spacing: 10) {
            Image(systemName: SocialPlatform.symbol(for: video.platform)).font(.title3).frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(video.title).lineLimit(2)
                Text((video.publishedAt ?? video.createdAt).formatted(date: .abbreviated, time: .omitted)).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 6)
            switch video.status {
            case .published: Text(video.metrics?.views.map { $0.formatted(.number.notation(.compactName)) } ?? "—").monospacedDigit().foregroundStyle(.secondary)
            case .failed: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red).help(video.error?.message ?? "")
            default: ProgressView().controlSize(.small)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var detail: some View {
        switch store.selection {
        case .video(let id)?:
            if let video = store.video(id) { VideoAnalyticsView(store: store, video: video).id(id) }
            else { ContentUnavailableView("Choose a video", systemImage: "play.rectangle") }
        default:
            if store.publications?.isEmpty == true {
                ContentUnavailableView("Nothing published yet", systemImage: "paperplane",
                                       description: Text("Publish a sequence with Export › Publish to Social, and its views and likes appear here."))
            } else {
                AnalyticsOverview(store: store)
            }
        }
    }
}

/// Totals for the filtered videos, and the report across all of them.
private struct AnalyticsOverview: View {
    let store: AnalyticsStore

    private func total(_ value: (PublicationMetrics) -> Int?) -> String {
        store.visible.compactMap { $0.metrics.flatMap(value) }.reduce(0, +).formatted(.number.notation(.compactName))
    }

    var body: some View {
        let videos = store.visible
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text("Overview").font(.title2.weight(.semibold))
                if store.needsReconnect { ReconnectNotice() }
                HStack(spacing: 12) {
                    StatTile(title: "Videos", value: videos.count.formatted())
                    StatTile(title: "Views", value: total(\.views))
                    StatTile(title: "Likes", value: total(\.likes))
                    StatTile(title: "Comments", value: total(\.comments))
                }
                if videos.contains(where: { $0.metrics?.views != nil }) {
                    ChartCard(title: "Most viewed") {
                        RankedBarChart(bars: videos.compactMap { video in video.metrics?.views.map { .init(id: video.id, name: video.title, value: $0) } }
                            .sorted { $0.value > $1.value }.prefix(8).map(\.self)) { store.selection = .video($0) }
                    }
                }
                ReportCard(title: "General Report", explanation: "Looks across all your published videos for what repeatedly works, and what to do next.",
                           report: store.general, isOutdated: false, isBusy: store.isWorking,
                           canWrite: store.publications?.contains { $0.metrics != nil } == true, pdfName: String(localized: "General Report"), pdfDetail: nil) {
                    store.writeGeneralReport(choice: $0)
                }
            }
            .padding(24)
        }
    }
}

private struct VideoAnalyticsView: View {
    let store: AnalyticsStore
    let video: Publication
    @State private var showsReadings = false
    @Environment(\.openURL) private var openURL
    @Environment(\.openWindow) private var openWindow

    private var detail: PublicationDetail? { store.details[video.id] }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                heading
                if video.isMorePrivateThanAsked { PrivateNotice(platform: SocialPlatform.name(for: video.platform)) }
                if store.needsReconnect { ReconnectNotice() }
                if video.status == .published { numbers } else { unfinished }
            }
            .padding(24)
        }
        .task(id: video.lastSyncedAt) { await store.loadDetail(video.id) }
        .sheet(isPresented: $showsReadings) { ReadingsSheet(title: video.title, metrics: detail?.metrics ?? []) }
    }

    private var heading: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                Text(video.title).font(.title2.weight(.semibold)).textSelection(.enabled)
                Text("\(SocialPlatform.name(for: video.platform)) · \(video.accountTitle)").foregroundStyle(.secondary)
                if let date = video.publishedAt {
                    Text("Published \(date.formatted(date: .abbreviated, time: .shortened))").font(.callout).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if let url = video.remoteUrl.flatMap(URL.init(string:)) { Button("Open Video", systemImage: "arrow.up.right") { openURL(url) } }
        }
    }

    @ViewBuilder
    private var unfinished: some View {
        if video.status == .failed {
            Label(video.error?.message ?? String(localized: "The video could not be published."), systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                ProgressView(value: Double(video.progressPercent), total: 100)
                Text("This video is still on its way. Its numbers appear here once it is published.").foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var numbers: some View {
        let metrics = video.metrics
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 130), spacing: 12)], spacing: 12) {
            StatTile(title: "Views", value: metrics?.views?.formatted() ?? "—")
            StatTile(title: "Likes", value: metrics?.likes?.formatted() ?? "—")
            StatTile(title: "Comments", value: metrics?.comments?.formatted() ?? "—")
            if let share = metrics?.averageViewPercent { StatTile(title: "Average Watched", value: "\(share.formatted(.number.precision(.fractionLength(0))))%") }
            if let minutes = metrics?.watchMinutes { StatTile(title: "Watch Time", value: Duration.seconds(minutes * 60).formatted(.units(allowed: [.hours, .minutes], width: .narrow))) }
        }
        if let detail {
            let note = detail.metrics.last.map { String(localized: "Last recorded \($0.capturedAt.formatted(date: .abbreviated, time: .shortened))") }
            ChartCard(title: "Views over time", note: note) {
                MetricHistoryChart(readings: MetricHistoryChart.readings(detail.metrics, published: video.publishedAt, value: \.views), unit: String(localized: "views"))
            }
            ChartCard(title: "Likes over time", note: note) {
                MetricHistoryChart(readings: MetricHistoryChart.readings(detail.metrics, published: video.publishedAt, value: \.likes), unit: String(localized: "likes"))
            }
            if !detail.metrics.isEmpty { Button("Show All Readings…") { showsReadings = true } }
            if !detail.retention.isEmpty {
                ChartCard(title: "How long people stay") {
                    RetentionChart(points: detail.retention.sorted { $0.ratio < $1.ratio }, duration: video.durationSeconds, outline: detail.outline)
                }
            }
            if !detail.traffic.isEmpty {
                ChartCard(title: "Where views come from") {
                    RankedBarChart(bars: detail.traffic.sorted { $0.views > $1.views }.prefix(8).map { .init(id: $0.source, name: $0.displayName, value: $0.views) })
                }
            }
            ReportCard(title: "Report", explanation: "Explains what worked in this video, what held it back and what to change.",
                       report: store.reports[video.id], isOutdated: video.reportOutdated, isBusy: store.isWorking, canWrite: !detail.metrics.isEmpty,
                       pdfName: video.title, pdfDetail: metrics.map(PastPerformance.numbers), improve: improve) {
                store.writeReport(for: video.id, choice: $0)
            }
        } else {
            ProgressView().frame(maxWidth: .infinity, minHeight: 200)
        }
    }

    /// Only offered while the film it came from is open: the agent needs it.
    private var improve: (() -> Void)? {
        guard let filmID = video.filmId.flatMap(UUID.init(uuidString:)), let film = ProjectDocumentController.shared.document(id: filmID) else { return nil }
        return {
            MarketplaceAgentLauncher.start(title: String(localized: "Improve \(video.title)"), instruction: """
                Make a better version of the sequence “\(video.sequenceName ?? video.title)” (sequence_id \(video.sequenceId ?? "unknown")) from what its published \
                version taught us. Read its report with the analytics tools (video_id \(video.id)) and the general report, then the timeline. Make the \
                changes that are clearly supported, keep the film’s meaning, and finish by listing what you changed and why.
                """, document: film)
            openWindow(id: AgentWindowID.value)
        }
    }
}

private struct ReconnectNotice: View {
    var body: some View {
        Label("A channel needs you to sign in again before its numbers can update. Use Export › Publish to Social to reconnect it.", systemImage: "exclamationmark.triangle.fill")
            .font(.callout).padding(10).background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
    }
}

/// The charts' numbers as a table.
private struct ReadingsSheet: View {
    let title: String
    let metrics: [PublicationMetrics]
    @Environment(\.dismiss) private var dismiss

    private struct Row: Identifiable { let id: Int; let metric: PublicationMetrics }

    var body: some View {
        VStack(spacing: 0) {
            HStack { Text(title).font(.headline).lineLimit(1); Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.defaultAction) }.padding(16)
            Divider()
            Table(metrics.enumerated().map { Row(id: $0.offset, metric: $0.element) }.reversed()) {
                TableColumn("Date") { Text($0.metric.capturedAt.formatted(date: .abbreviated, time: .shortened)) }
                TableColumn("Views") { Text($0.metric.views?.formatted() ?? "—").monospacedDigit() }
                TableColumn("Likes") { Text($0.metric.likes?.formatted() ?? "—").monospacedDigit() }
                TableColumn("Comments") { Text($0.metric.comments?.formatted() ?? "—").monospacedDigit() }
            }
            .frame(maxHeight: .infinity)
        }
        .frame(width: 620, height: 480)
    }
}

/// A report and what can be done with it.
struct ReportCard: View {
    let title: LocalizedStringKey
    let explanation: LocalizedStringKey
    let report: PerformanceReport?
    let isOutdated: Bool
    let isBusy: Bool
    let canWrite: Bool
    let pdfName: String
    let pdfDetail: String?
    var improve: (() -> Void)?
    let write: (AIChoice) -> Void
    @State private var isPicking = false
    @State private var exportError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.headline)
                    if let report {
                        Text("Updated \(report.updatedAt.formatted(date: .abbreviated, time: .shortened))\(report.model.map { " · \($0)" } ?? "")").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if let report { Button("Export PDF…", systemImage: "square.and.arrow.up") { export(report) } }
                Button(report == nil ? "Write Report…" : "Update Report…", systemImage: "sparkles") { isPicking = true }
                    .disabled(isBusy || !canWrite)
                    .popover(isPresented: $isPicking, arrowEdge: .top) { WriteReportPopover(isUpdate: report != nil, write: write) }
            }
            if let report {
                if isOutdated { Label("New numbers have arrived since this was written.", systemImage: "clock.arrow.circlepath").font(.callout).foregroundStyle(.secondary) }
                ReportContentView(content: report.content)
                if let improve { Button("Improve with AI Director", systemImage: "wand.and.stars", action: improve) }
            } else {
                Text(explanation).foregroundStyle(.secondary)
                if !canWrite { Text("It can be written once the first numbers are in.").font(.callout).foregroundStyle(.secondary) }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))
        .alert("Couldn’t Export", isPresented: Binding(get: { exportError != nil }, set: { if !$0 { exportError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(exportError ?? "") }
    }

    private func export(_ report: PerformanceReport) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.nameFieldStringValue = pdfName.replacingOccurrences(of: "[/:]", with: "-", options: .regularExpression) + ".pdf"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try ReportPDF.write(report.content, title: pdfName, detail: pdfDetail, date: report.updatedAt, to: url) }
        catch { exportError = error.localizedDescription }
    }
}

private struct WriteReportPopover: View {
    let isUpdate: Bool
    let write: (AIChoice) -> Void
    @State private var choice: AIChoice? = AIChoiceMemory.text.last
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(isUpdate ? "Update the Report" : "Write a Report").font(.headline)
            AIModelPicker(purpose: .text, selection: $choice)
            HStack {
                Spacer()
                Button(isUpdate ? "Update" : "Write", systemImage: "sparkles") { if let choice { write(choice) }; dismiss() }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(choice == nil)
            }
        }
        .padding(16).frame(width: 300)
    }
}

/// A report on paper: blocks are kept whole and moved to the next page when they don't fit.
@MainActor
enum ReportPDF {
    static let page = CGSize(width: 595, height: 842)
    static let margin: CGFloat = 48

    static func write(_ content: ReportContent, title: String, detail: String?, date: Date, to url: URL) throws {
        var box = CGRect(origin: .zero, size: page)
        guard let pdf = CGContext(url as CFURL, mediaBox: &box, nil) else { throw CocoaError(.fileWriteUnknown) }
        var top = page.height - margin
        pdf.beginPDFPage(nil)
        for block in blocks(content, title: title, detail: detail, date: date) {
            let renderer = ImageRenderer(content: block.frame(width: page.width - margin * 2, alignment: .leading).environment(\.colorScheme, .light))
            renderer.render { size, draw in
                if top - size.height < margin, top < page.height - margin {
                    pdf.endPDFPage()
                    pdf.beginPDFPage(nil)
                    top = page.height - margin
                }
                pdf.saveGState()
                pdf.translateBy(x: margin, y: top - size.height)
                draw(pdf)
                pdf.restoreGState()
                top -= size.height + 12
            }
        }
        pdf.endPDFPage()
        pdf.closePDF()
    }

    private static func blocks(_ content: ReportContent, title: String, detail: String?, date: Date) -> [AnyView] {
        var result = [AnyView(VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.system(size: 20, weight: .bold))
            Text([detail, date.formatted(date: .long, time: .omitted)].compactMap(\.self).joined(separator: " · ")).font(.system(size: 10)).foregroundStyle(.secondary)
        }), AnyView(Text(content.headline).font(.system(size: 14, weight: .semibold))), AnyView(Text(content.summary).font(.system(size: 11)))]
        func add(_ heading: LocalizedStringKey, _ rows: [ReportRow]) {
            guard let first = rows.first else { return }
            // A heading never ends a page on its own.
            result.append(AnyView(VStack(alignment: .leading, spacing: 8) { Text(heading).font(.system(size: 13, weight: .semibold)); first }.font(.system(size: 11)).padding(.top, 8)))
            result += rows.dropFirst().map { AnyView($0.font(.system(size: 11))) }
        }
        add("What worked", content.strengths.map { ReportRow(symbol: "checkmark.circle.fill", tint: ReportStyle.good, title: $0.title, detail: $0.detail) })
        add("What held it back", content.problems.map { ReportRow(symbol: "exclamationmark.triangle.fill", tint: ReportStyle.serious, title: $0.title, detail: $0.detail) })
        add("What to change", content.suggestions.map { ReportRow(symbol: $0.symbol, tint: .blue, title: $0.title, detail: $0.detail, note: $0.timeRange) })
        return result
    }
}
