import CoreGraphics
import Foundation
import RxAgentSDK
import SwiftData
import Testing
@testable import film_workflow

/// Layered graphics, on-device triage, audience apps and questions. Nothing here calls
/// a model or the server: both are replaced by scripts.
@Suite(.serialized) @MainActor
struct BroadcastAudienceTests {
    /// A server that remembers what it was asked.
    private final class Server: @unchecked Sendable {
        private let lock = NSLock()
        private var calls: [String] = []
        private var app: LiveApp?
        private var votes = [0, 0, 0]
        var log: [String] { lock.withLock { calls } }
        func vote(_ counts: [Int]) { lock.withLock { votes = counts } }

        var api: LiveAppAPI {
            LiveAppAPI(send: { method, path, body in
                try self.lock.withLock {
                    self.calls.append("\(method) \(path)")
                    if method == "POST" {
                        let draft = try JSONDecoder().decode(LiveAppDraft.self, from: body!)
                        self.app = LiveApp(id: "11111111-2222-3333", code: "abcd2345", url: "https://cut.flowcy.dev/live/abcd2345",
                                           title: draft.title, status: .open, fields: draft.fields)
                    } else if method == "PATCH", String(decoding: body!, as: UTF8.self).contains("closed") { self.app?.status = .closed }
                    return try JSONEncoder().encode(["app": self.app!])
                }
            }, fetch: { _ in
                try self.lock.withLock {
                    var data = self.app!.empty
                    data.total = self.votes.reduce(0, +)
                    data.fields[0].total = data.total
                    for index in data.fields[0].options.indices {
                        data.fields[0].options[index].count = self.votes[index]
                        data.fields[0].options[index].share = Double(self.votes[index]) / Double(max(1, data.total))
                    }
                    return try JSONEncoder().encode(data)
                }
            })
        }
    }

    private final class Prompts {
        var requests: [DirectorRequest] = []
        var answers: [DirectorDecision] = []
        func decide(_ request: DirectorRequest) -> DirectorDecision {
            requests.append(request)
            return answers.isEmpty ? DirectorDecision(action: .none, name: "", detail: "", options: []) : answers.removeFirst()
        }
    }

    private func eventually(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<200 where !condition() { try await Task.sleep(for: .milliseconds(50)) }
        try #require(condition(), "\(what)")
    }

    private func film(_ work: (ProjectDocument) async throws -> Void) async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).flowcycut")
        defer { try? FileManager.default.removeItem(at: url) }
        let film = try ProjectDocument.create(at: url, mode: .streaming)
        try await work(film)
        await film.close()
    }

    private func onAir(_ desk: BroadcastDesk, in film: ProjectDocument) async throws {
        film.broadcastDesk = desk
        desk.putSource(try await BroadcastGraphics.prepare("Feed", animated: false, in: film))
        desk.start()
        try await eventually("preview") { desk.ready(desk.edited) && desk.programImage != nil }
        desk.take()
        #expect(desk.canStart)
    }

    @Test func severalGraphicsShareTheScreenAndCombineIntoOne() async throws {
        try await film { film in
            let desk = BroadcastDesk(document: film)
            try await onAir(desk, in: film)
            let maya = try await BroadcastGraphics.prepare("Maya", animated: false, in: film)
            let score = try await BroadcastGraphics.prepare("Score", animated: true, in: film)
            desk.stage(maya, select: true)
            desk.stage(score, select: true)
            #expect(desk.previewGraphics == [maya.id, score.id] && desk.currentLayer?.id == score.id)
            var moved = try #require(desk.show.staged.last)
            moved.frame = CGRect(x: 0.5, y: 0.1, width: 0.4, height: 0.2)
            desk.setLayer(moved)
            try await eventually("ready") { desk.canTake }
            desk.take()
            #expect(desk.liveOverlays.map(\.id) == [maya.id, score.id])

            desk.combine([maya.id, score.id], named: "Lower thirds")
            let group = try #require(desk.show.staged.first)
            #expect(desk.show.staged.count == 1 && group.kind == .group)
            #expect(desk.liveOverlays.map(\.id) == [maya.id, score.id])
            desk.take()
            #expect(desk.liveOverlays == [group])
            #expect(group.parts.map(\.id) == [maya.id, score.id] && group.parts[1].frame == moved.frame)
            var half = group
            half.frame = CGRect(x: 0, y: 0, width: 0.5, height: 0.5)
            #expect(half.parts[1].frame == CGRect(x: 0.25, y: 0.05, width: 0.2, height: 0.1))
            desk.setLayer(half)
            #expect(desk.previewedGraphics == [half] && desk.liveOverlays == [group])
            desk.take()
            #expect(desk.liveOverlays == [half])

            desk.addToScene(half)
            let layer = try #require(desk.edited.sources.last)
            #expect(layer.kind == .group && Set(layer.nested.map(\.id)).isDisjoint(with: half.nested.map(\.id)))
            desk.save()
            #expect(BroadcastDesk(document: film).show.staged == [half])
            desk.separate(half.id)
            #expect(desk.show.staged.map(\.id) == [maya.id, score.id] && desk.liveOverlays == [half])
            desk.setPreview(score.id, visible: true)
            desk.take()
            #expect(desk.liveOverlays.map(\.id) == [score.id])
        }
    }

    @Test func anEditReachesProgramOnlyWhenItIsPublished() async throws {
        try await film { film in
            let desk = BroadcastDesk(document: film)
            try await onAir(desk, in: film)
            let title = try await BroadcastGraphics.prepare("Maya", animated: false, in: film)
            desk.stage(title, select: true)
            let item = try #require(desk.show.staged.first)
            try await eventually("ready") { desk.canTake }
            desk.take()
            #expect(desk.liveOverlays == [item])
            // What the editor writes when the operator changes the words.
            let file = BroadcastGraphics.folder(of: item, in: film).appending(path: "src/Composition.tsx")
            let source = try String(contentsOf: file, encoding: .utf8)
            #expect(source.contains("\"Maya\""))
            try source.replacingOccurrences(of: "\"Maya\"", with: "\"Maya Chen\"").write(to: file, atomically: true, encoding: .utf8)
            try desk.reloadGraphic(item)
            let edited = try #require(desk.show.staged.first)
            #expect(edited.revision != item.revision && desk.liveOverlays == [item] && desk.previewedGraphics == [edited])
            #expect(BroadcastGraphics.project(of: edited, in: film)?.compositionSource.contains("Maya Chen") == true)
            try await eventually("update") { desk.canTake }
            desk.take()
            #expect(desk.liveOverlays == [edited])
        }
    }

    @Test func onlyTheOperatorCanOpenAVoteAndTakeItsGraphics() async throws {
        try await film { film in
            let server = Server()
            let desk = BroadcastDesk(document: film, apps: server.api)
            try await onAir(desk, in: film)
            for permission in DirectorPermission.allCases { desk.director.set(permission, true) }
            desk.director.resume()
            desk.hear("Start vote Harbor or Canyon")
            #expect(server.log.isEmpty && desk.show.apps == nil)
            let draft = try #require(LiveAppDraft.vote("Which map next?", options: ["Harbor", "Canyon", "Glacier"]))
            let ids = try await desk.publish(draft)
            for id in ids { desk.setPreview(id, visible: true) }
            try await eventually("preview ready") { desk.canTake }
            #expect(desk.liveOverlays.isEmpty)
            desk.take()
            #expect(server.log == ["POST apps"])
            let app = try #require(desk.show.apps?.first)
            #expect(desk.announced?.code == app.code && app.link != nil)
            #expect(Set(desk.liveOverlays.map(\.id)) == [app.artwork?.results, app.artwork?.code])
            #expect(desk.liveOverlays.contains { $0.liveApp == app.code })
            server.vote([1, 6, 3])
            try await eventually("votes") { desk.audience.results[app.code]?.total == 10 }
            #expect(desk.audience.results[app.code]?.fields[0].options[1].share == 0.6)

            desk.hear("Close vote")
            #expect(desk.show.apps?.first?.status == .open)
            try await desk.setStatus(.closed, of: app)
            #expect(desk.show.apps?.first?.status == .closed && desk.show.apps?.first?.artwork == app.artwork)
        }
    }

    @Test func aMissingDetailIsAskedAndTheAnswerContinuesTheRequest() async throws {
        let prompts = Prompts()
        let director = BroadcastDirector(agent: DirectorAgent(triage: { prompts.decide($0) }))
        director.set(.generate, true)
        director.resume()
        var staged: [String] = []
        let actions = BroadcastDirector.Actions(readyScenes: [], change: { _ in false },
            generate: { name, _ in .init(name: name, kind: .image, locator: "local") },
            stage: { staged.append($0.name) }, ready: { _ in true }, preview: { _ in true })
        prompts.answers = [.init(action: .ask, name: "Which title?", detail: "", options: ["Red", "Blue"]),
                           .init(action: .text, name: "Red", detail: "", options: [])]
        await director.receive("Add the team name", actions: actions)?.value
        let question = try #require(director.question)
        #expect(question.text == "Which title?" && staged.isEmpty)
        await director.answer("Red", actions: actions)?.value
        try await eventually("graphic staged") { staged == ["Red"] }
        #expect(director.question == nil && prompts.requests.last?.question == question)
        #expect(prompts.requests.last?.earlier.last?.contains("Asked you") == true)

        prompts.answers = [.init(action: .ask, name: "Which color?", detail: "", options: ["Red", "Blue"])]
        await director.receive("Draw something colorful there", actions: actions)?.value
        #expect(director.question?.options == ["Red", "Blue"])
        director.pause()
        #expect(director.question == nil && director.answer("Red", actions: actions) == nil)
    }

    @Test func theOnDeviceModelDecidesAndKeepsEveryWordForTheDrawing() {
        let request = DirectorRequest(phrases: ["Draw a gold comet, seven turns, top left"], scenes: ["Studio"], graphics: ["Score"], showing: ["Score"])
        func cue(_ action: DirectorDecision.Action, _ name: String = "", _ detail: String = "", options: [String] = [], canDraw: Bool = true) -> DirectorCue? {
            DirectorTriage.cue(for: .init(action: action, name: name, detail: detail, options: options), request: request, canDraw: canDraw)
        }
        guard case .generate("Comet", .remotion(let brief)) = cue(.draw, "Comet", "A comet") else { Issue.record("No drawing"); return }
        #expect(brief.contains("seven turns, top left") && brief.contains("Summary: A comet"))
        #expect(cue(.draw, "Comet", canDraw: false) == .generate("Comet", .animatedTitle))
        #expect(cue(.scene, "studio") == .change("Studio") && cue(.scene, "Beach") == nil)
        #expect(cue(.none, "x") == nil)
        #expect(DirectorTriage.prompt(request).contains("In Preview: Score"))
    }

    /// Mistakes a small model really made with ordinary conversation.
    @Test func smallModelMistakesNeverReachTheScreen() {
        func cue(_ phrase: String, _ decision: DirectorDecision, question: DirectorQuestion? = nil) -> DirectorCue? {
            DirectorTriage.cue(for: decision, request: .init(phrases: [phrase], question: question), canDraw: true)
        }
        // Small talk isn't a caption, but an answer can be.
        let echo = DirectorDecision(action: .text, name: "今天天气不错，大家吃饭了吗？", detail: "", options: [])
        #expect(cue("今天天气不错，大家吃饭了吗", echo) == nil)
        #expect(cue("今天天气不错，大家吃饭了吗", echo, question: DirectorQuestion("Which words?")) != nil)
    }

    @Test func retiredVoiceAndAgentActionsAreRejected() throws {
        for phrase in ["Start a vote Red or Blue", "Close the vote.", "Hide overlay Maya", "Show graphic Maya", "Create scene Test"] {
            #expect(DirectorCue.parse(phrase) == .invalid)
        }
        for action in ["vote", "close_vote", "webapp", "edit", "show", "hide", "create_scene"] {
            #expect(throws: DirectorAgent.Failure.self) {
                try DirectorAgent.cue(in: #"{"action":"\#(action)","name":"Map","brief":"Blue","options":["A","B"]}"#)
            }
        }
        #expect(try DirectorAgent.cue(in: #"{"action":"ask","question":"Which team?","options":["Red"]}"#)
                == DirectorQuestion("Which team?", options: ["Red"]).map(DirectorCue.ask))
    }

    @Test func messagesAreReadWithTheOwnersRequest() async throws {
        let app = LiveApp(id: "11111111-2222-3333", code: "abcd2345", url: "https://cut.flowcy.dev/live/abcd2345", title: "Hi", status: .open,
                          fields: [.init(id: "note", kind: .text, label: "Say hi")])
        let api = LiveAppAPI(send: { method, path, body in
            #expect(method == "GET" && path == "apps/11111111-2222-3333" && body == nil)
            return Data(#"{"app":{},"messages":[{"fieldId":"note","text":"Hello","at":"2026-12-31T21:45:09.932Z"}]}"#.utf8)
        }, fetch: { _ in Issue.record("Messages are not public"); return Data() })
        let messages = try await api.messages(app)
        #expect(messages.map(\.text) == ["Hello"] && messages[0].date != nil)
    }

    @Test func designedPagesMustDeclareWhatTheyCollect() throws {
        let form = #"{"title":"Guess","fields":[{"id":"winner","kind":"choice","label":"Who wins?","options":["Red","Blue"]},{"id":"note","kind":"text","label":"Why?"}]}"#
        let page = "<!doctype html><button onclick=\"live.submit({})\">Go</button>"
        let draft = try LiveAppDesign.read("```json\n\(form)\n```\n```html\n\(page)\n```")
        #expect(draft.page == page && draft.fields.map(\.id) == ["winner", "note"] && draft.fields[0].options.count == 2)
        for bad in ["```json\n\(form)\n```", "```json\n\(form)\n```\n```html\n<p>static</p>\n```",
                    "```json\n{\"title\":\"x\",\"fields\":[]}\n```\n```html\n\(page)\n```"] {
            #expect(throws: LiveAppDesign.Invalid.self) { try LiveAppDesign.read(bad) }
        }
    }

    @Test func olderShowsKeepTheAgentTheyWereSetUpWith() throws {
        let agent = DirectorAgent(triage: { _ in .init(action: .none, name: "", detail: "", options: []) })
        agent.restore(.init(agent: "codex"))
        #expect(agent.backend == .codex && !agent.listensOnDevice && agent.canDraw)
        agent.restore(.init(agent: "codex", listensOnDevice: true))
        #expect(agent.listensOnDevice && agent.label.contains("Apple Intelligence"))
    }
}
