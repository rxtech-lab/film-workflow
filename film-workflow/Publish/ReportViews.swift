import SwiftUI

/// A review or a report: what worked, what held it back, what to change.
/// Used before publishing, for a published video and for the whole channel.
struct ReportContentView: View {
    let content: ReportContent

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 6) {
                Text(content.headline).font(.title3.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
                Text(content.summary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            findings("What worked", content.strengths, symbol: "checkmark.circle.fill", tint: ReportStyle.good)
            findings("What held it back", content.problems, symbol: "exclamationmark.triangle.fill", tint: ReportStyle.serious)
            if !content.suggestions.isEmpty {
                section("What to change") {
                    ForEach(Array(content.suggestions.enumerated()), id: \.offset) { _, suggestion in
                        ReportRow(symbol: suggestion.symbol, tint: .accentColor, title: suggestion.title, detail: suggestion.detail, note: suggestion.timeRange)
                    }
                }
            }
        }
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func findings(_ title: LocalizedStringKey, _ rows: [ReportContent.Finding], symbol: String, tint: Color) -> some View {
        if !rows.isEmpty {
            section(title) {
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    ReportRow(symbol: symbol, tint: tint, title: row.title, detail: row.detail)
                }
            }
        }
    }

    private func section<Rows: View>(_ title: LocalizedStringKey, @ViewBuilder rows: () -> Rows) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.headline)
            rows()
        }
    }
}

struct ReportRow: View {
    let symbol: String
    let tint: Color
    let title: String
    let detail: String
    var note: String?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: symbol).foregroundStyle(tint).frame(width: 18).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(title).fontWeight(.medium)
                    if let note { Text(note).font(.caption.monospacedDigit()).foregroundStyle(.secondary) }
                }
                Text(detail).foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}

enum ReportStyle {
    static let good = Color(red: 0x0A / 255, green: 0xAC / 255, blue: 0x23 / 255)
    static let serious = Color.orange
}

/// The last look before a video goes out: what a model makes of this cut,
/// given how earlier ones did. Advice only; publishing never waits for it.
struct PublishReviewView: View {
    @Bindable var draft: PublishDraft
    let improve: (String) -> Void
    @State private var choice: AIChoice? = AIChoiceMemory.text.last
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        HStack(spacing: 0) {
            summary.frame(width: 270)
            Divider()
            advice.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear {
            // Nobody has to ask for it once a model has been picked before.
            if draft.review == nil || draft.reviewIsStale, !draft.isReviewing, let choice { draft.startReview(choice) }
        }
        .onDisappear { draft.stopReview() }
        .alert("Use the previous 3D render?", isPresented: Binding(get: { draft.pendingSnapshot != nil }, set: { if !$0 { draft.pendingSnapshot = nil } }),
               presenting: draft.pendingSnapshot) { snapshot in
            Button("Use Rendered Footage") { draft.confirmSnapshot(snapshot) }
            Button("Cancel", role: .cancel) {}
        } message: { snapshot in
            Text("The source or settings changed, a scene is missing, or the latest render failed. The video will use the last successful render for \(snapshot.outdated.joined(separator: ", ")).")
        }
        .alert("Unable to Publish", isPresented: Binding(get: { draft.error != nil }, set: { if !$0 { draft.error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(draft.error ?? "") }
    }

    private var summary: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if let image = draft.studio?.image {
                    Image(decorative: image, scale: 1).resizable().scaledToFit().clipShape(RoundedRectangle(cornerRadius: 8))
                }
                Text(draft.title).font(.headline).fixedSize(horizontal: false, vertical: true)
                Label(draft.account.title, systemImage: SocialPlatform.symbol(for: draft.account.platform)).foregroundStyle(.secondary)
                if let field = draft.schema?.properties["visibility"], let value = draft.values["visibility"]?.text,
                   let name = field.options?.first(where: { $0.value == value })?.title {
                    LabeledContent(field.title, value: name).font(.callout)
                }
                LabeledContent("Length", value: ReportContent.Suggestion.clock(draft.duration)).font(.callout)
            }
            .padding(20)
        }
    }

    @ViewBuilder
    private var advice: some View {
        if let review = draft.review, !draft.isReviewing {
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if draft.reviewIsStale {
                            Label("The details have changed since this review.", systemImage: "clock.arrow.circlepath").font(.callout).foregroundStyle(.secondary)
                        }
                        ReportContentView(content: review)
                    }
                    .padding(20)
                }
                Divider()
                HStack {
                    AIModelPicker(purpose: .text, selection: $choice).frame(maxWidth: 230)
                    Button("Review Again") { if let choice { draft.startReview(choice) } }.disabled(choice == nil)
                    Spacer()
                    Button("Improve with AI Director", systemImage: "wand.and.stars") {
                        guard let instruction = draft.improvementInstruction else { return }
                        openWindow(id: AgentWindowID.value)
                        improve(instruction)
                    }
                    .help("Hands these suggestions and past reports to the agent, which edits the sequence")
                }
                .padding(.horizontal, 20).padding(.vertical, 10)
            }
        } else if draft.isReviewing {
            VStack(spacing: 14) {
                ProgressView()
                Text("Watching the video and comparing it with your earlier ones…").foregroundStyle(.secondary)
                Button("Skip Review") { draft.stopReview() }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(spacing: 14) {
                Image(systemName: "sparkle.magnifyingglass").font(.system(size: 32, weight: .light)).foregroundStyle(.secondary)
                Text("Get suggestions before you publish").font(.headline)
                Text(draft.reviewError ?? String(localized: "A model looks at this cut and at how your earlier videos did, then suggests what to improve. You can also publish right away."))
                    .foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 380)
                AIModelPicker(purpose: .text, selection: $choice).frame(maxWidth: 260)
                Button("Review This Video", systemImage: "sparkles") { if let choice { draft.startReview(choice) } }.disabled(choice == nil)
            }
            .padding(30)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
