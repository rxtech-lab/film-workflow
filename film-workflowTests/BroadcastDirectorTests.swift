@preconcurrency import AVFoundation
import AppKit
import CoreImage
import Foundation
import SwiftData
import RxAgentSDK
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
            }, generate: { name, style in
                self.rendering()
                return BroadcastSource(name: name, kind: style == .title ? .image : .animation, locator: "local")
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
        case none, grantShowLate, revokeShow, revokeGenerate, pause, manualChange, switchScene, dismiss, enableDirect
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
            case .enableDirect: director.updatesStreamDirectly = true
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

    @Test func retryUsesTheOriginalBriefAndNeverTakesItLive() async throws {
        let director = BroadcastDirector()
        director.set(.generate, true)
        director.set(.show, true)
        director.resume()
        let show = Show()
        var failed = show.actions
        failed.generate = { _, _ in throw DirectorAgent.Failure(message: "Timed out") }
        await director.receive("Generate Remotion New Year border", actions: failed)?.value
        let event = try #require(director.events.first)
        #expect(event.failedGraphic == .generate("New Year border", .remotion(brief: "New Year border")))
        director.updatesStreamDirectly = true
        director.set(.generate, false)
        #expect(director.retryGraphic(event.id, actions: show.actions) == nil)
        director.set(.generate, true)
        await director.retryGraphic(event.id, actions: show.actions)?.value
        #expect(show.staged.map(\.name) == ["New Year border"])
        #expect(show.displays.isEmpty)
        #expect(director.events.first?.failedGraphic == nil)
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

/// Speech outside the fixed English commands, answered by an RxAgentSDK client.
@MainActor
struct DirectorAgentTests {
    /// Replies in order, and records what the engine was sent.
    private final class ScriptedClient: AgentClient, @unchecked Sendable {
        let id: AgentClientID = "scripted"
        let displayName = "Scripted"
        let provider = AgentProvider.claudeCode
        let capabilities = AgentCapabilities.claudeCodeDefaults
        private let lock = NSLock()
        private var replies: [String]
        private var sent: [AgentSendRequest] = []
        private let deltaDelay: Duration
        private let chunkSize: Int
        private let finishDelay: Duration
        var requests: [AgentSendRequest] { lock.withLock { sent } }
        /// Runs on the main actor once the answer is on its way.
        let during: @MainActor @Sendable () -> Void

        init(_ replies: [String], deltaDelay: Duration = .zero, chunkSize: Int = 1, finishDelay: Duration = .zero,
             during: @escaping @MainActor @Sendable () -> Void = {}) {
            self.replies = replies
            self.deltaDelay = deltaDelay
            self.chunkSize = chunkSize
            self.finishDelay = finishDelay
            self.during = during
        }

        func isAvailable() async -> Bool { true }
        func availableModels() async -> [RxAgentSDK.AgentModelOption] { [] }
        func availableReasoningLevels() async -> [AgentReasoningOption] { [] }
        func cancel(turn: UUID) async {}
        func send(_ request: AgentSendRequest) -> AsyncStream<AgentEvent> {
            let reply = lock.withLock {
                sent.append(request)
                return replies.isEmpty ? #"{"action":"none"}"# : replies.removeFirst()
            }
            return AsyncStream { continuation in
                let task = Task { @MainActor in
                    during()
                    var remaining = reply[...]
                    while !remaining.isEmpty {
                        if deltaDelay > .zero { try await Task.sleep(for: deltaDelay) }
                        continuation.yield(.textDelta(String(remaining.prefix(chunkSize))))
                        remaining = remaining.dropFirst(chunkSize)
                    }
                    continuation.yield(.turnEnded(TurnResult()))
                    if finishDelay > .zero { try await Task.sleep(for: finishDelay) }
                    continuation.finish()
                }
                continuation.onTermination = { _ in task.cancel() }
            }
        }
    }

    @Test func activeCompositionOutlivesTheIdleTimeoutAndDoesNotWaitForTeardown() async throws {
        let reply = Self.drawing.replacingOccurrences(of: "GOAL", with: "进球")
        let client = ScriptedClient([reply], deltaDelay: .milliseconds(60), chunkSize: 80, finishDelay: .seconds(5))
        let agent = DirectorAgent(client: client)
        var received: [Int] = []
        let answer = try await agent.complete(instructions: DirectorComposition.instructions, prompt: "Draw a scoreboard",
                                              timeout: .milliseconds(350), maximumDuration: .seconds(3)) {
            received.append($0)
        }
        #expect(answer == reply)
        #expect(received.last == reply.utf8.count)
        let composition = try await DirectorComposition.read(answer)
        #expect(composition.frames == 18 && composition.source.contains("进球"))
    }

    @Test func stalledAndEndlessGenerationsAreBounded() async throws {
        for stalled in [true, false] {
            let client = ScriptedClient([String(repeating: "x", count: 50)],
                                        deltaDelay: stalled ? .seconds(4) : .milliseconds(20))
            let agent = DirectorAgent(client: client)
            do {
                _ = try await agent.complete(instructions: "Test", prompt: "Draw",
                                             timeout: .milliseconds(200), maximumDuration: .milliseconds(500))
                Issue.record("A stalled or overlong generation succeeded")
            } catch let error as DirectorAgent.Failure {
                #expect(error.message.contains(stalled ? "stopped responding" : "time limit"))
            }
        }
    }

    private final class Screen {
        var staged: [BroadcastSource] = []
        var displays: [String] = []
        var actions: BroadcastDirector.Actions {
            .init(readyScenes: [BroadcastScene(name: "Gameplay")], create: { _ in true }, change: { _ in true },
                  generate: { name, style in
                      BroadcastSource(name: name, kind: style == .title ? .image : .animation, locator: "local")
                  }, stage: { self.staged.append($0) }, ready: { _ in true }, display: { name, id in
                      self.displays.append(self.staged.first { $0.id == id }?.name ?? name ?? "Dismissed")
                      return true
                  }, graphics: ["Score"])
        }
    }

    private func director(_ client: ScriptedClient, granting: [DirectorPermission] = DirectorPermission.allCases) -> BroadcastDirector {
        let director = BroadcastDirector(agent: DirectorAgent(client: client))
        for permission in granting { director.set(permission, true) }
        director.resume()
        return director
    }

    private func settle(_ director: BroadcastDirector) async throws {
        for _ in 0..<200 where director.rendering { try await Task.sleep(for: .milliseconds(5)) }
    }

    @Test func aChineseRequestPutsTheWordsOnScreen() async throws {
        let client = ScriptedClient([
            "等你说要写什么。\n{\"action\":\"none\"}",
            "把“生日快乐”放到屏幕上。\n{\"action\":\"text\",\"text\":\"生日快乐\"}"
        ])
        let director = director(client), screen = Screen()
        await director.receive("嗯，能不能给我加一点文字在屏幕上？", actions: screen.actions)?.value
        #expect(screen.staged.isEmpty)
        await director.receive("写着呃生日快乐。", actions: screen.actions)?.value
        try await settle(director)
        #expect(screen.displays == ["生日快乐"])
        #expect(director.events.first?.action == "Previewing 生日快乐")
        // The second question carries the first line, and neither can use a tool.
        #expect(client.requests.last?.prompt.contains("能不能给我加一点文字在屏幕上") == true)
        #expect(client.requests.allSatisfy { $0.allowedTools == [] && $0.mcpServers.isEmpty })
        let turn = try #require(director.events.first.flatMap { director.agent?.turns[$0.id] })
        #expect(turn.summary == "把“生日快乐”放到屏幕上。" && !turn.working && turn.error == nil)
    }

    @Test func fixedCommandsStayInstantAndFree() async throws {
        let client = ScriptedClient([])
        let director = director(client), screen = Screen()
        await director.receive("Generate overlay Maya", actions: screen.actions)?.value
        #expect(screen.displays == ["Maya"])
        #expect(client.requests.isEmpty)
        await director.receive("Take a look at this", actions: screen.actions)?.value
        #expect(client.requests.count == 1)
    }

    @Test func switchesDecideWhatAnAnswerMayDo() async throws {
        let text = "Adding it.\n{\"action\":\"text\",\"text\":\"Hello\"}"
        let off = ScriptedClient([text])
        let silent = director(off, granting: [])
        await silent.receive("Please add some text", actions: Screen().actions)?.value
        #expect(off.requests.isEmpty)

        let screen = Screen()
        let limited = director(ScriptedClient([text]), granting: [.show])
        await limited.receive("Please add some text", actions: screen.actions)?.value
        #expect(screen.staged.isEmpty && screen.displays.isEmpty)
        #expect(limited.events.first?.action == "“Generate overlays” is off")
    }

    @Test func anOperatorChangeWhileTheAgentThinksKeepsTheResultOffAir() async throws {
        final class Box { weak var director: BroadcastDirector? }
        let box = Box()
        let client = ScriptedClient(["Adding it.\n{\"action\":\"text\",\"text\":\"Hello\"}"]) { box.director?.manualChange() }
        let director = director(client), screen = Screen()
        box.director = director
        await director.receive("Please add some text", actions: screen.actions)?.value
        try await settle(director)
        #expect(screen.staged.map(\.name) == ["Hello"])
        #expect(screen.displays.isEmpty)
    }

    @Test func pausingDiscardsAnAnswerInFlight() async throws {
        final class Box { weak var director: BroadcastDirector? }
        let box = Box()
        let client = ScriptedClient(["Adding it.\n{\"action\":\"text\",\"text\":\"Hello\"}"]) {
            box.director?.pause()
            box.director?.resume()
        }
        let director = director(client), screen = Screen()
        box.director = director
        await director.receive("Please add some text", actions: screen.actions)?.value
        try await settle(director)
        #expect(screen.staged.isEmpty && screen.displays.isEmpty)
    }

    @Test func linesHeardWhileThinkingAreAskedTogether() async throws {
        let client = ScriptedClient([])
        let director = director(client), screen = Screen()
        let task = director.receive("First sentence here", actions: screen.actions)
        director.receive("Second sentence here", actions: screen.actions)
        director.receive("Third sentence here", actions: screen.actions)
        await task?.value
        #expect(client.requests.count <= 2)
        #expect(client.requests.last?.prompt.contains("Third sentence here") == true)
    }

    private static let drawing = """
        ```tsx
        import React from 'react';
        import { AbsoluteFill, useCurrentFrame } from 'remotion';
        export const COMPOSITION_DURATION_IN_FRAMES = 18;
        export const MyComposition = () => {
          const frame = useCurrentFrame();
          return <AbsoluteFill>
            <div style={{position:'absolute', left:48, top:34, width:368, height:70, borderRadius:14,
                         opacity:Math.min(1,frame/10), fontFamily:'Helvetica Neue', fontWeight:700,
                         backgroundColor:'#10182f', color:'white', fontSize:24, lineHeight:'70px'}}>
              <div style={{position:'absolute',left:26}}>HOME</div>
              <div style={{position:'absolute',left:124,width:120,backgroundColor:'#ffbb33',
                           color:'#10182f',fontSize:32,textAlign:'center'}}>2 – 1</div>
              <div style={{position:'absolute',left:270}}>AWAY</div>
            </div>
            <div style={{position:'absolute', left:890+frame*10, top:44, width:140, height:92,
                         backgroundColor:'#ffbb33', borderRadius:18, color:'#10182f',
                         fontSize:32, fontFamily:'Helvetica Neue', fontWeight:800,
                         lineHeight:'92px', textAlign:'center'}}>GOAL</div>
          </AbsoluteFill>;
        };
        ```
        """

    @Test func remotionCuesKeepTheBriefSeparateFromTheName() throws {
        let brief = "Animate a gold circle across the top right, keeping the speaker visible and leaving the rest transparent."
        let expected = DirectorCue.generate("Sun", .remotion(brief: brief))
        #expect(try DirectorAgent.cue(in: """
            I'll draw a sun.
            {"action":"remotion","name":"Sun","brief":"\(brief)"}
            """) == expected)
        for prefix in ["Generate animated overlay", "Generate Remotion", "Draw Remotion"] {
            #expect(DirectorCue.parse("\(prefix) \(brief)", withAgent: true) ==
                    .generate(String(brief.dropLast().prefix(80)), .remotion(brief: String(brief.dropLast()))))
        }
        #expect(throws: DirectorAgent.Failure.self) {
            try DirectorAgent.cue(in: #"{"action":"remotion","name":"Sun","brief":" "}"#)
        }
    }

    @Test func authoringWaitsForGeneratePermission() async throws {
        let client = ScriptedClient([#"{"action":"remotion","name":"Sun","brief":"Draw a sun"}"#])
        let director = director(client, granting: [.show])
        let screen = Screen()
        await director.receive("Draw a sun", actions: screen.actions)?.value
        await director.receive("Generate Remotion a sun", actions: screen.actions)?.value
        #expect(client.requests.count == 1)
        #expect(director.events.last?.action == "“Generate overlays” is off")
        #expect(screen.staged.isEmpty && screen.displays.isEmpty)
    }

    @Test(arguments: ["import '../secret';", "import a from 'fs';", "fetch('example')", "registerRoot(MyComposition)",
                      "export const COMPOSITION_DURATION_IN_FRAMES = 999999;"])
    func invalidCompositionsNeverReachTheRenderer(_ code: String) async throws {
        let bad = Self.drawing.replacingOccurrences(of: "export const COMPOSITION_DURATION_IN_FRAMES = 18;",
                                                   with: code.hasPrefix("export") ? code : "export const COMPOSITION_DURATION_IN_FRAMES = 18;\n\(code)")
        await #expect(throws: DirectorComposition.Invalid.self) { try await DirectorComposition.read(bad) }
    }

    @Test func invalidAgentDesignDoesNotFallBackToATitle() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).flowcycut")
        defer { try? FileManager.default.removeItem(at: url) }
        let film = try ProjectDocument.create(at: url, mode: .streaming)
        let broken = Self.drawing.replacingOccurrences(of: "const frame = useCurrentFrame();", with: "const frame = missingFrame;")
        let client = ScriptedClient([broken, "second bad reply"])
        let agent = DirectorAgent(client: client)
        await #expect(throws: DirectorComposition.Invalid.self) {
            try await BroadcastGraphics.generate("Maya", style: .animatedTitle, agent: agent, in: film)
        }
        #expect(client.requests.count == 2)
        #expect(client.requests.last?.prompt.contains("missingFrame") == true)
        #expect(client.requests.last?.prompt.contains(film.storage.packageURL.path) == false)
        #expect(try film.container.mainContext.fetchCount(FetchDescriptor<RemotionProject>()) == 0)
        await film.close()
    }

    @Test func customAnimationReachesProgramThroughMotionSwift() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).flowcycut")
        defer { try? FileManager.default.removeItem(at: url) }
        let film = try ProjectDocument.create(at: url, mode: .streaming)
        let client = ScriptedClient([
            "Drawing the score.\n" + #"{"action":"remotion","name":"Score","brief":"Gold GOAL badge moving across the upper right and a 2–1 scoreboard for 18 frames"}"#,
            "Incomplete file", Self.drawing
        ])
        let desk = BroadcastDesk(document: film, agent: DirectorAgent(client: client))
        film.broadcastDesk = desk
        #if DEBUG
        let scene = try BroadcastUITestFixture.makeShow(in: film).scenes[0]
        desk.putSource(scene.sources[0])
        #else
        desk.putSource(try await BroadcastGraphics.prepare("Feed", animated: false, in: film))
        #endif
        desk.start()
        for _ in 0..<100 where !desk.ready(desk.edited) || desk.programImage == nil {
            try await Task.sleep(for: .milliseconds(50))
        }
        desk.take()
        #expect(desk.canStart)
        desk.director.updatesStreamDirectly = true
        desk.director.resume()
        desk.director.set(.generate, true)
        desk.director.set(.show, true)
        desk.hear("Can you animate a gold goal badge and a 2–1 scoreboard?")
        for _ in 0..<600 where desk.liveOverlay == nil {
            try await Task.sleep(for: .milliseconds(50))
            if !desk.director.rendering && desk.director.agent?.working == false { break }
        }
        let item = try #require(desk.liveOverlay, "\(desk.director.events.first?.action ?? "No action")")
        #expect(item.name == "Score" && item.kind == .animation)
        #expect(item.frame == BroadcastSource.full && desk.program.sources.last == item)
        #expect(desk.show.staged == [item])
        #expect(client.requests.count == 3)
        #expect(client.requests.allSatisfy { $0.allowedTools == [] && $0.mcpServers.isEmpty && $0.localTools.isEmpty })
        #expect(client.requests.last?.contextText.contains("MotionSwift") == true)
        #expect(client.requests.last?.prompt.contains("Gold GOAL") == true)
        let projects = try film.container.mainContext.fetch(FetchDescriptor<RemotionProject>())
        #expect(projects.count == 1 && projects.first?.compositionSource.contains("890+frame*10") == true)
        #expect(projects.first?.durationSeconds == 0.6 && projects.first?.transparentBackground == true)
        let movie = try await BroadcastMovie(url: film.storage.absoluteURL(for: item.locator))
        let reader = try BroadcastMovie.Reader(movie)
        var frames: [CIImage] = []
        while let frame = try reader.next() { frames.append(frame.image) }
        #expect(frames.count == 18)
        let first = try #require(frames.first), last = try #require(frames.last)
        #expect(first.extent == BroadcastCompositor.canvas)
        let context = CIContext()
        func alpha(_ image: CIImage, x: CGFloat) -> UInt8 {
            var pixel = [UInt8](repeating: 0, count: 4)
            context.render(image, toBitmap: &pixel, rowBytes: 4, bounds: CGRect(x: x, y: 605, width: 1, height: 1),
                           format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
            return pixel[3]
        }
        #expect(alpha(first, x: 960) > 230 && alpha(last, x: 960) == 0)
        #expect(alpha(first, x: 1130) == 0 && alpha(last, x: 1130) > 230)
        // Check the actual program pixels after playback holds the last frame.
        func goalVisible() -> Bool {
            guard let program = desk.programImage else { return false }
            var pixel = [UInt8](repeating: 0, count: 4)
            context.render(CIImage(cgImage: program), toBitmap: &pixel, rowBytes: 4,
                           bounds: CGRect(x: 1188, y: 655, width: 1, height: 1), format: .RGBA8,
                           colorSpace: CGColorSpaceCreateDeviceRGB())
            return pixel[0] > 225 && pixel[1] > 140 && pixel[2] < 100
        }
        for _ in 0..<100 where !goalVisible() { try await Task.sleep(for: .milliseconds(50)) }
        #expect(goalVisible())
        if let folder = ProcessInfo.processInfo.environment["RX_BROADCAST_CAPTURE"], let program = desk.programImage {
            let data = try #require(NSBitmapImageRep(cgImage: program).representation(using: .png, properties: [:]))
            try data.write(to: URL(fileURLWithPath: folder).appendingPathComponent("program.png"))
        }
        desk.hear("Hide overlay")
        #expect(desk.liveOverlay == nil)
        var moved = item
        moved.frame = CGRect(x: 0.1, y: 0.2, width: 0.5, height: 0.5)
        desk.setLayer(moved)
        desk.hear("Show overlay Score")
        #expect(desk.liveOverlay == moved)
        await film.close()
        let reopened = try ProjectDocument.open(url)
        #expect(BroadcastDesk(document: reopened).show.staged == [moved])
        await reopened.close()
    }

    @Test func readsCuesAndReportsAnswersWithoutOne() throws {
        #expect(try DirectorAgent.cue(in: "ok\n```json\n{\"action\":\"scene\",\"name\":\"Gameplay\"}\n```") == .change("Gameplay"))
        #expect(try DirectorAgent.cue(in: "{\"action\":\"hide\"}") == .dismiss)
        #expect(try DirectorAgent.cue(in: "{\"action\":\"none\"}") == nil)
        #expect(throws: DirectorAgent.Failure.self) { try DirectorAgent.cue(in: "I can't help with that.") }
        #expect(throws: DirectorAgent.Failure.self) { try DirectorAgent.cue(in: "{\"action\":\"text\",\"text\":\" \"}") }
    }
}
