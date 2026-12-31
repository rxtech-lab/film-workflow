import SwiftUI

/// What the director heard, what the agent is answering as it streams in, and
/// what was done about it. Newest first, like the transcript in the panel.
struct DirectorActivityView: View {
    let desk: BroadcastDesk
    var settings: () -> Void

    var body: some View {
        let director = desk.director
        let speech = desk.speech
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(director.agent?.label ?? "Spoken commands only").font(.headline).lineLimit(1)
                    Text(speech.status).font(.caption).foregroundStyle(.secondary).lineLimit(1).help(speech.status)
                }
                Spacer()
                Button("Choose Agent…", action: settings).buttonBorderShape(.capsule)
            }
            .padding(16)
            Divider()
            if director.events.isEmpty && speech.partial.isEmpty {
                ContentUnavailableView("Nothing heard yet", systemImage: "waveform",
                                       description: Text("Start the director and speak. The transcript and the agent’s answers appear here."))
                    .frame(maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 16) {
                        if !speech.partial.isEmpty {
                            Text(speech.partial).foregroundStyle(.secondary)
                        }
                        ForEach(director.events) { event in
                            entry(event, turn: director.agent?.turns[event.id])
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
                }
            }
        }
        .frame(width: 400, height: 460)
        .accessibilityIdentifier("broadcast.director.activity.content")
    }

    private func entry(_ event: BroadcastDirector.Event, turn: DirectorAgent.Turn?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(event.phrase).fontWeight(.medium).textSelection(.enabled)
            if let turn {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    if turn.working { ProgressView().controlSize(.mini) }
                    else { Image(systemName: "sparkles").foregroundStyle(.secondary) }
                    if turn.summary.isEmpty && turn.error == nil {
                        Text(turn.working ? "Thinking…" : "No change needed").foregroundStyle(.secondary)
                    } else {
                        Text(turn.summary).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }
                if let error = turn.error {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).textSelection(.enabled)
                }
            }
            DirectorOutcome(desk: desk, event: event)
        }
        .font(.callout)
    }
}

/// The result of one sentence, shared by the panel and the popover.
struct DirectorOutcome: View {
    let desk: BroadcastDesk
    let event: BroadcastDirector.Event

    var body: some View {
        if let action = event.action, event.failedGraphic != nil {
            Label(action, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).textSelection(.enabled)
            Button("Retry off air") { desk.retryGraphic(event.id) }
                .controlSize(.small)
                .disabled(desk.director.rendering || desk.director.ticket(.generate) == nil)
        } else if let action = event.action {
            Label(action, systemImage: "arrow.turn.down.right").foregroundStyle(.secondary)
        } else if desk.director.renderID == event.id {
            Label(desk.directorProgress?.status ?? String(localized: "Preparing graphic…"), systemImage: "hourglass")
                .foregroundStyle(.secondary)
        }
    }
}

extension RenderProgress {
    var status: String {
        switch stage {
        case .starting: detail ?? String(localized: "Preparing graphic…")
        case .bundling, .gettingCompositions: String(localized: "Compiling graphic…")
        case .rendering: String(localized: "Rendering graphic…")
        case .encoding: String(localized: "Encoding graphic…")
        }
    }
}
