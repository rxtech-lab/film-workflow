@preconcurrency import AVFoundation
import Foundation
import Speech
import Testing
@testable import film_workflow

@MainActor
struct BroadcastDirectorTests {
    /// The renderer deliberately returns a usable graphic even when canceled.
    /// Hooks run while each asynchronous action is in flight, without timing assumptions.
    @MainActor
    private final class Show {
        let gameplay = BroadcastScene(name: "Gameplay")
        var created: [String] = []
        var cuts: [UUID] = []
        var staged: [BroadcastSource] = []
        var displays: [String] = []
        var rendering: () -> Void = {}
        var ready: (UUID) -> Bool = { _ in true }
        var beforeReply: () -> Void = {}
        var match: UUID?

        var actions: BroadcastDirector.Actions {
            .init(readyScenes: [gameplay], create: { name in
                self.created.append(name)
                return true
            }, change: { id in
                self.cuts.append(id)
                return true
            }, generate: { name, animated in
                self.rendering()
                return BroadcastSource(name: name, kind: animated ? .animation : .image, locator: "local")
            }, stage: { self.staged.append($0) }, ready: ready, display: { name, id in
                if let id {
                    guard let graphic = self.staged.first(where: { $0.id == id }) else { return false }
                    self.displays.append(graphic.name)
                } else {
                    self.displays.append(name ?? "Dismissed")
                }
                return true
            })
        }
    }

    @Test func defaultIsPausedAndNoPermissionsAreGranted() async {
        let director = BroadcastDirector()
        let show = Show()
        #expect(director.paused)
        #expect(director.grants.isEmpty)
        director.receive("Create scene Standby", actions: show.actions)
        #expect(director.events.isEmpty)
        director.resume()
        for cue in ["Create scene Desk", "Switch to Gameplay", "Introduce Maya", "Show overlay Score"] {
            await director.receive(cue, actions: show.actions)?.value
        }
        #expect(director.events.count == 4)
        #expect(show.created.isEmpty && show.cuts.isEmpty && show.staged.isEmpty && show.displays.isEmpty)
    }

    @Test(arguments: DirectorPermission.allCases)
    func eachPermissionAuthorizesOnlyItsOwnAction(_ permission: DirectorPermission) async {
        let director = BroadcastDirector()
        let show = Show()
        director.set(permission, true)
        director.resume()
        let script = ["Create scene Highlights", "Switch to missing", "Switch to Gameplay.",
                      "Generate overlay Maya.", "Show graphic Score", "Hide overlay"]
        for cue in script { await director.receive(cue, actions: show.actions)?.value }
        #expect(show.created == (permission == .create ? ["Highlights"] : []))
        #expect(show.cuts == (permission == .change ? [show.gameplay.id] : []))
        #expect(show.staged.map(\.kind) == (permission == .generate ? [.image] : []))
        #expect(show.displays == (permission == .show ? ["Score", "Dismissed"] : []))
        #expect(director.events.filter { $0.action != nil }.count == (permission == .show ? 2 : 1))
    }

    @Test func repeatedFinalTranscriptDoesNotRepeatTheAction() {
        let director = BroadcastDirector()
        let show = Show()
        director.set(.create, true)
        director.resume()
        director.receive("Create scene Highlights.", actions: show.actions)
        director.receive("  create   SCENE highlights! ", actions: show.actions)
        #expect(show.created == ["Highlights"])
        #expect(director.events.map(\.phrase) == ["Create scene Highlights."])
        #expect(director.events.first?.action == "Prepared Highlights")
    }

    @Test func pauseInvalidatesEveryOutstandingTicketEvenAfterResume() {
        let director = BroadcastDirector()
        director.resume()
        for permission in DirectorPermission.allCases { director.set(permission, true) }
        let prior = DirectorPermission.allCases.compactMap { director.ticket($0) }
        director.pause()
        director.resume()
        #expect(prior.allSatisfy { !director.valid($0) })
        #expect(DirectorPermission.allCases.allSatisfy { director.valid(director.ticket($0)) })
    }

    @Test func repeatCueAfterSceneOrGraphicBecomesReady() {
        let director = BroadcastDirector()
        let show = Show()
        director.set(.change, true)
        director.set(.show, true)
        director.resume()
        var warmingUp = show.actions
        warmingUp.readyScenes = []
        warmingUp.display = { _, _ in false }
        for actions in [warmingUp, show.actions, show.actions] {
            director.receive("Switch to Gameplay", actions: actions)
            director.receive("Show overlay Score", actions: actions)
        }
        #expect(show.cuts == [show.gameplay.id])
        #expect(show.displays == ["Score"])
    }

    @Test func busyOrFailedRenderAllowsImmediateRetry() async {
        let director = BroadcastDirector()
        let show = Show()
        director.set(.generate, true)
        director.resume()
        let first = director.receive("Introduce Maya", actions: show.actions)
        director.receive("Introduce Maya.", actions: show.actions)
        director.receive("Introduce Jamie", actions: show.actions)
        #expect(director.events.count == 2)
        await first?.value
        #expect(show.staged.map(\.name) == ["Maya"])

        var failed = show.actions
        failed.generate = { _, _ in throw CocoaError(.fileWriteUnknown) }
        await director.receive("Introduce Jamie", actions: failed)?.value
        #expect(director.events.count == 3)
        #expect(show.staged.map(\.name) == ["Maya"])
        await director.receive("Introduce Jamie", actions: show.actions)?.value
        await director.receive("Introduce Jamie.", actions: show.actions)?.value
        #expect(show.staged.map(\.name) == ["Maya", "Jamie"])
        #expect(show.displays.isEmpty)
    }

    @Test func aFreshGraphicCanBeHiddenEvenAfterARecentDismissal() async {
        let director = BroadcastDirector()
        let show = Show()
        director.set(.show, true)
        director.set(.generate, true)
        director.resume()
        for cue in ["Show graphic Score", "Hide overlay", "Hide overlay.",
                    "Show graphic Score", "Hide overlay", "Introduce Maya", "Hide overlay"] {
            await director.receive(cue, actions: show.actions)?.value
        }
        #expect(show.displays == ["Score", "Dismissed", "Score", "Dismissed", "Maya", "Dismissed"])
    }

    @Test func anIncompleteCommandCannotBecomeATopicChange() async {
        let show = Show()
        let director = BroadcastDirector { _, _ in show.gameplay.id }
        director.set(.change, true)
        director.resume()
        for cue in ["Create scene.", "Prepare scene", "Switch to", "Change scene.", "Introduce."] {
            await director.receive(cue, actions: show.actions)?.value
        }
        #expect(show.cuts.isEmpty)
    }

    enum Interruption: CaseIterable {
        case none, grantShowLate, revokeShow, revokeGenerate, pause, manualChange, switchScene, dismiss
    }

    @Test(arguments: Interruption.allCases)
    func delayedAnimationRespectsCurrentPermissionsAndIntent(_ interruption: Interruption) async {
        let director = BroadcastDirector()
        let show = Show()
        director.set(.generate, true)
        director.set(.show, interruption != .grantShowLate)
        director.set(.change, true)
        director.resume()
        show.rendering = { [unowned show] in
            switch interruption {
            case .none: break
            case .grantShowLate: director.set(.show, true)
            case .revokeShow:
                director.set(.show, false)
                director.set(.show, true)
            case .revokeGenerate:
                director.set(.generate, false)
                director.set(.generate, true)
            case .pause:
                director.pause()
                director.resume()
            case .manualChange: director.manualChange()
            case .switchScene: director.receive("Switch to Gameplay", actions: show.actions)
            case .dismiss: director.receive("Dismiss overlay", actions: show.actions)
            }
        }
        await director.receive("Introduce Maya", actions: show.actions)?.value
        let canceled = interruption == .revokeGenerate || interruption == .pause
        #expect(show.staged.map(\.kind) == (canceled ? [] : [.animation]))
        #expect(show.displays == (interruption == .none ? ["Maya"] : interruption == .dismiss ? ["Dismissed"] : []))
        #expect(show.cuts.count == (interruption == .switchScene ? 1 : 0))
        #expect(!director.rendering)
    }

    @Test func revocationDuringReadinessCheckPreventsDisplay() async {
        let director = BroadcastDirector()
        let show = Show()
        director.set(.generate, true)
        director.set(.show, true)
        director.resume()
        show.ready = { _ in
            director.set(.show, false)
            return true
        }
        await director.receive("Generate animated overlay Maya", actions: show.actions)?.value
        #expect(show.staged.map(\.name) == ["Maya"])
        #expect(show.displays.isEmpty)
        #expect(director.events.first?.action == "Staged Maya")
    }

    @Test func lateOrInvalidTopicMatchesCannotChangeProgram() async {
        let show = Show()
        let director = BroadcastDirector { _, _ in
            show.beforeReply()
            return show.match
        }
        director.set(.change, true)
        director.resume()
        show.match = show.gameplay.id
        show.beforeReply = { [unowned director] in director.manualChange() }
        await director.receive("Let's start playing", actions: show.actions)?.value
        show.beforeReply = { [unowned director] in
            director.set(.change, false)
            director.set(.change, true)
        }
        await director.receive("Time for the next round", actions: show.actions)?.value
        show.beforeReply = {}
        show.match = UUID()
        await director.receive("Here comes the next game", actions: show.actions)?.value
        show.match = show.gameplay.id
        await director.receive("She'll overlay my idea.", actions: show.actions)?.value
        #expect(show.cuts.isEmpty)
        await director.receive("And now for some gameplay", actions: show.actions)?.value
        #expect(show.cuts == [show.gameplay.id])
    }

    @Test func speechQueueDropsOldestAndConvertsProgramAudioWithoutAModel() async throws {
        let input = BroadcastSpeechInput()
        let packets = input.open()
        let stereo = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        for index in 0..<30 {
            let pcm = try #require(AVAudioPCMBuffer(pcmFormat: stereo, frameCapacity: 1600))
            pcm.frameLength = pcm.frameCapacity
            for channel in 0..<2 {
                pcm.floatChannelData?[channel].initialize(repeating: Float(index) / 30, count: 1600)
            }
            input.submit(pcm)
        }
        input.close()
        let mono = try #require(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000,
                                              channels: 1, interleaved: true))
        let converted = AsyncStream.makeStream(of: AnalyzerInput.self)
        await BroadcastSpeechInput.convert(packets, to: mono, sink: converted.continuation)
        var count = 0
        for await _ in converted.stream { count += 1 }
        #expect(count == 12)
    }
}
