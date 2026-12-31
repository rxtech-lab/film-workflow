import MotionSwiftUI
import OSLog
import SwiftUI

/// A live, silent MotionSwift composition above each step of both welcome sheets.
struct SetupClip: View {
    let name: String
    let description: LocalizedStringKey

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var player: MotionPlayer?
    @State private var loadFailed = false

    var body: some View {
        ZStack {
            Color(red: 1, green: 210 / 255, blue: 63 / 255)
            if loadFailed || player?.renderError != nil {
                Image(systemName: "film").font(.system(size: 72)).foregroundStyle(.black.opacity(0.7))
            } else if let player, player.displayedFrame != nil {
                MotionView(player: player)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(description)
        .overlay(alignment: .bottomTrailing) {
            if let player, player.displayedFrame != nil, player.renderError == nil {
                Button { player.togglePlayback() } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.black.opacity(0.7))
                        .frame(width: 28, height: 28)
                        .background(.white.opacity(0.55), in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help(player.isPlaying ? "Pause" : "Play")
                .accessibilityLabel(player.isPlaying ? "Pause" : "Play")
                .accessibilityIdentifier("setup.clip.playback")
                .padding(12)
            }
        }
        .task(id: name) {
            loadFailed = false
            do {
                let next = try await SetupClipProject.player(for: name)
                try Task.checkCancellation()
                player = next
                // Frame zero is the blank background used to hide the loop point.
                if reduceMotion { next.seek(to: SetupClipProject.posterFrame) } else { next.play() }
            } catch is CancellationError {
            } catch {
                loadFailed = true
                MotionSwiftEngine.logger.error("Could not load setup clip \(name): \(error.localizedDescription)")
            }
        }
        .onChange(of: reduceMotion) { _, reduced in
            if reduced { player?.pause() }
        }
        .onDisappear { player?.pause() }
    }
}

extension SetupClip {
    init(step: SetupStep) {
        let description: LocalizedStringKey = switch step {
        case .hello: "An idea is typed, and the agent turns it into a video."
        case .account: "The pointer clicks Sign In, and a check mark appears."
        case .agent: "The pointer picks an agent, then clicks Next."
        case .buttons: "The pointer clicks Agent, Play and Export in the editor."
        case .video: "The pointer picks an idea, then clicks Make My Video."
        }
        self.init(name: step.rawValue, description: description)
    }
}
