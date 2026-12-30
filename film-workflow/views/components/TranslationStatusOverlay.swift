import SwiftData
import SwiftUI

/// Non-blocking status overlay shown in the editor window while a translation job runs,
/// completes, or fails — with a direct shortcut into the Agent window to inspect live tool calls.
struct TranslationStatusOverlay: View {
    let documentID: UUID
    @Environment(\.openWindow) private var openWindow
    @State private var coordinator = TranslationCoordinator.shared

    var body: some View {
        let jobs = coordinator.jobs(for: documentID)
        if let job = coordinator.selectedJob(for: documentID) {
            VStack(alignment: .leading, spacing: 8) {
                if jobs.count > 1 {
                    taskSwitcherBar(jobs: jobs, current: job)
                    Divider()
                }
                HStack(spacing: 8) {
                    statusIcon(for: job)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(headerTitle(for: job))
                            .font(.callout.weight(.semibold))
                            .lineLimit(1)
                        Text(job.statusText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    Spacer(minLength: 8)
                    Button {
                        coordinator.dismiss(jobID: job.id, documentID: documentID)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help(job.isRunning ? "Cancel this translation" : "Dismiss")
                }

                if let error = job.errorMessage, !error.isEmpty {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .lineLimit(3)
                }

                HStack(spacing: 6) {
                    Label(job.agentLabel, systemImage: "sparkles")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    if let thinking = job.thinkingLabel {
                        Text("·")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                        Label(thinking, systemImage: "brain")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    if let scope = job.sequenceScope, !scope.summaryParts.isEmpty {
                        Text("·")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                        Text(scope.summaryParts.joined(separator: ", "))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                }

                HStack(spacing: 8) {
                    Button {
                        AppNavigation.shared.pendingAgentThreadID = job.threadID
                        openWindow(id: AgentWindowID.value)
                    } label: {
                        Label("Open Agent", systemImage: "sparkles")
                    }
                    .controlSize(.small)
                    .buttonStyle(.bordered)

                    Spacer()

                    if job.isRunning {
                        Button("Cancel", role: .cancel) {
                            coordinator.cancel(jobID: job.id, documentID: documentID)
                        }
                        .controlSize(.small)
                        .buttonStyle(.bordered)
                    } else {
                        Button("Done") {
                            coordinator.dismiss(jobID: job.id, documentID: documentID)
                        }
                        .controlSize(.small)
                        .buttonStyle(.borderedProminent)
                    }
                }
            }
            .padding(12)
            .frame(width: 348)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.18), radius: 12, y: 4)
            .padding(16)
            .transition(.move(edge: .bottom).combined(with: .opacity))
            .accessibilityIdentifier("translation.statusOverlay")
        }
    }

    private func taskSwitcherBar(
        jobs: [TranslationCoordinator.ActiveJob],
        current: TranslationCoordinator.ActiveJob
    ) -> some View {
        let index = jobs.firstIndex(where: { $0.id == current.id }) ?? 0
        let runningCount = jobs.filter(\.isRunning).count
        return HStack(spacing: 6) {
            Menu {
                ForEach(jobs) { item in
                    let lang = CaptionTranslationAvailability.displayName(item.targetLanguage)
                    let stateSuffix = item.isRunning
                        ? String(localized: "Translating…")
                        : (item.errorMessage != nil ? String(localized: "Failed") : String(localized: "Done"))
                    Toggle(isOn: Binding(
                        get: { item.id == current.id },
                        set: { if $0 { coordinator.selectJob(item.id, for: documentID) } }
                    )) {
                        Text("\(item.targetName) → \(lang) (\(stateSuffix))")
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "globe")
                        .font(.caption2.weight(.semibold))
                    Text("\(index + 1) of \(jobs.count)")
                        .font(.caption.weight(.semibold).monospacedDigit())
                    if runningCount > 0 {
                        Text("· \(runningCount) active")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Color.primary.opacity(0.07), in: Capsule())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityIdentifier("translation.statusOverlay.taskMenu")

            Spacer()

            HStack(spacing: 2) {
                Button {
                    coordinator.selectPreviousJob(for: documentID)
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.caption2.weight(.semibold))
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.borderless)
                .help("Previous translation task")
                .accessibilityIdentifier("translation.statusOverlay.previous")

                Button {
                    coordinator.selectNextJob(for: documentID)
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.borderless)
                .help("Next translation task")
                .accessibilityIdentifier("translation.statusOverlay.next")
            }
        }
    }

    @ViewBuilder
    private func statusIcon(for job: TranslationCoordinator.ActiveJob) -> some View {
        if job.isRunning {
            ProgressView()
                .controlSize(.small)
        } else if job.errorMessage != nil {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
        } else {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
        }
    }

    private func headerTitle(for job: TranslationCoordinator.ActiveJob) -> String {
        let lang = CaptionTranslationAvailability.displayName(job.targetLanguage)
        if job.isRunning {
            return String(localized: "Translating \(job.targetName) → \(lang)")
        } else if job.errorMessage != nil {
            return String(localized: "\(job.targetName) → \(lang) Failed")
        } else {
            return String(localized: "\(job.targetName) → \(lang)")
        }
    }
}

/// Hosts `TranslationSheet` and `TranslationStatusOverlay` for an editor window.
struct EditorTranslationHost: ViewModifier {
    @Bindable var state: EditorWindowState
    let document: ProjectDocument
    @Environment(\.modelContext) private var modelContext

    func body(content: Content) -> some View {
        content
            .sheet(item: $state.translationSheet) { request in
                TranslationSheet(
                    target: request.target,
                    document: document,
                    initialLanguage: request.initialLanguage,
                    onStart: { translationRequest in
                        state.translationSheet = nil
                        TranslationCoordinator.shared.start(translationRequest, document: document, context: modelContext)
                    },
                    onCancel: {
                        state.translationSheet = nil
                    }
                )
            }
            .overlay(alignment: .bottomTrailing) {
                VStack(alignment: .trailing, spacing: 0) {
                    PublishStatusOverlay(documentID: document.id)
                    TranslationStatusOverlay(documentID: document.id)
                }
            }
    }
}
