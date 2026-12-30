import AppKit
import RxAgentSDK
import SwiftData
import SwiftUI
import Testing

@testable import film_workflow

@MainActor
@Suite("Agent chat presets")
struct AgentPresetTests {
    private func query(atEndOf text: String) -> AgentComposerQuery? {
        AgentComposerQuery(draft: text, selection: NSRange(location: text.utf16.count, length: 0))
    }

    @Test("Each category exposes twenty distinct, usable directions from a bare @")
    func catalog() throws {
        let all = AgentPreset.all
        #expect(all.count == 80)
        #expect(Set(all.map(\.id)).count == 80)
        #expect(Set(all.map(\.name)).count == 80)
        #expect(Set(all.map(\.prompt)).count == 80)
        let query = try #require(query(atEndOf: "@"))
        for category in AgentPreset.Category.allCases {
            let items = query.suggestions(targets: [], filter: .category(category))
            #expect(items.count == 20)
            #expect(items.map(\.id) == all.filter { $0.category == category }.map(\.id))
        }
        for preset in all {
            #expect(!preset.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            let sent = AgentPreset.agentText(preset.token)
            #expect(sent.contains(preset.prompt))
            #expect(AgentPreset.draftText(sent) == preset.token)
            #expect(AgentPreset.portableText(AgentPreset.editorText(preset.token)) == preset.token)
        }
    }

    @Test("All 80 presets render distinct thumbnails at chat size")
    func thumbnails() throws {
        var thumbnailIDs: [Data: String] = [:]
        for preset in AgentPreset.all {
            let thumbnail = AgentPresetThumbnail(preset: preset).frame(width: 64, height: 64)
            let image = try #require(ImageRenderer(content: thumbnail).cgImage, "Failed to render \(preset.id)")
            let pixels = try #require(image.dataProvider?.data as Data?)
            #expect(pixels.contains { $0 != 0 }, "Empty thumbnail for \(preset.id)")
            let duplicate = thumbnailIDs.updateValue(preset.id, forKey: pixels)
            #expect(duplicate == nil, "Duplicate thumbnail for \(preset.id)")
        }
        #expect(thumbnailIDs.count == 80)
    }

    @Test("Search distinguishes footage and presets with matching names and preserves slash commands")
    func suggestionKinds() throws {
        let clip = AgentTargetOption(kind: .music, projectUUID: UUID(), name: "Neon Drive")
        let query = try #require(query(atEndOf: "Score @nEoN dR"))
        let suggestions = query.suggestions(targets: [clip], filter: .all)
        #expect(Set(suggestions.map(\.insertion)) == ["@[music-01]", clip.token])
        #expect(query.suggestions(targets: [clip], filter: .footage).map(\.id) == [clip.id])
        #expect(query.suggestions(targets: [clip], filter: .category(.style)).isEmpty)
        let command = try #require(self.query(atEndOf: "/comp"))
        #expect(command.suggestions(targets: [clip], filter: .all).map(\.id) == ["/compact"])
    }

    @Test("Autocomplete ignores existing tokens, email addresses, other lines and nonempty selections")
    func noActiveQuery() {
        for text in ["a@example.com", "use @music:Neon Drive", "@[music-01] ", "@Neon\nnext", "https://test"] {
            #expect(query(atEndOf: text) == nil)
        }
        #expect(AgentComposerQuery(draft: "@neon", selection: NSRange(1..<5)) == nil)
    }

    @Test("Applying a suggestion edits only the query at the cursor and respects UTF-16 offsets")
    func insertAtCaret() throws {
        let prefix = "🎞️ 开场 @[music-01] "
        let input = prefix + "@golden h"
        let draft = input + " for the reveal"
        let cursor = NSRange(location: input.utf16.count, length: 0)
        let query = try #require(AgentComposerQuery(draft: draft, selection: cursor))
        let item = try #require(query.suggestions(targets: [], filter: .category(.style)).first)
        let result = query.applying(item, to: draft)
        let expected = prefix + "@[style-01]"
        #expect(result.text == expected + " for the reveal")
        #expect(result.selection == NSRange(location: expected.utf16.count, length: 0))
        #expect(query.applying(item, to: input).text == expected + " ")
    }

    @Test("Context expands selected directions, leaving user text and unknown tokens intact")
    func contextAndHistory() {
        let draft = "🎬 @[music-01] with @[style-01]\n@music:Intro @[music-99] @Golden Hour (Style preset: mine)"
        let sent = AgentPreset.agentText(draft)
        let display = "🎬 @Neon Drive with @Golden Hour\n@music:Intro @[music-99] @Golden Hour (Style preset: mine)"
        #expect(AgentPreset.displayText(sent) == display)
        #expect(AgentPreset.displayText(draft) == display)
        #expect(AgentPreset.draftText(sent) == draft)
        #expect(film_workflow.AgentThread.titleLine(from: sent) == "🎬 @Neon Drive with @Golden Hour")
    }

    @Test("Immediate and queued turns deliver preset prompts and reopen as editable chips", .timeLimit(.minutes(1)))
    func sendAndReload() async throws {
        let (requests, capture) = AsyncStream<AgentSendRequest>.makeStream()
        let agent = Agent(clients: [PresetTestClient(capture: capture)])
        defer {
            agent.stop()
            capture.finish()
        }
        let music = try #require(AgentPreset.all.first { $0.id == "music-01" })
        let style = try #require(AgentPreset.all.first { $0.id == "style-01" })
        let opening = "Score the intro \(music.token)"
        let followUp = "Light the skyline \(style.token)"
        let image = AgentAttachment(kind: .image(Data([1, 2, 3]), mimeType: "image/png"), label: "Skyline")

        // Both submissions run on the main actor before the first stream can complete.
        AgentPreset.send(opening, to: agent)
        agent.draftAttachments = [image]
        AgentPreset.send(followUp, to: agent)
        #expect(agent.draftAttachments.isEmpty)
        #expect(agent.queuedTurns.map(\.text) == [AgentPreset.agentText(followUp)])

        var turns: [AgentSendRequest] = []
        for await request in requests.prefix(2) { turns.append(request) }
        try #require(turns.count == 2)
        #expect(turns[0].prompt.contains(music.prompt))
        #expect(turns[0].attachments.isEmpty)
        #expect(turns[1].prompt.contains(style.prompt))
        #expect(!turns[1].prompt.contains(music.prompt))
        #expect(turns[1].attachments == [image])
        #expect(turns[1].history.map(\.plainText) == [turns[0].prompt])
        #expect(agent.queuedTurns.isEmpty)

        let schema = Schema([film_workflow.AgentThread.self, film_workflow.AgentMessage.self])
        let container = try ModelContainer(for: schema, configurations: [
            ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        ])
        let context = ModelContext(container)
        let thread = film_workflow.AgentThread()
        context.insert(thread)
        AgentTranscriptStore.saveTranscript(from: agent.thread, to: thread, context: context)
        try context.save()

        let reloaded = ModelContext(container)
        let saved = try #require(try reloaded.fetch(FetchDescriptor<film_workflow.AgentThread>()).first)
        let history = AgentTranscriptStore.load(saved).replayableHistory()
        #expect(saved.displayTitle == "Score the intro @Neon Drive")
        #expect(history.map(\.plainText) == turns.map(\.prompt))
        #expect(history.map { AgentPreset.draftText($0.plainText) } == [opening, followUp])
        #expect(history.last?.attachments == [image])
    }

    @Test("Removing a thumbnail drops all its chips and prompts while preserving the selected text")
    func removePreset() throws {
        let draft = "🎹 @[music-01] keep @[style-01] and @[music-01] end"
        let selected = AgentPreset.selected(in: draft)
        #expect(selected.map(\.id) == ["music-01", "style-01"])
        let music = try #require(selected.first)
        let style = try #require(selected.last)
        let selection = (draft as NSString).range(of: "keep @[style-01] and @[music-01] end")
        let result = music.removing(from: draft, selection: selection)
        #expect(result.text == "🎹 keep @[style-01] and end")
        #expect((result.text as NSString).substring(with: result.selection) == "keep @[style-01] and end")
        let sent = AgentPreset.agentText(result.text)
        #expect(!sent.contains(music.prompt))
        #expect(sent.contains(style.prompt))
    }

    @Test("Each TextKit chip occupies one character and maps back to its complete draft token")
    func editorRoundTrip() {
        let draft = "🎥 @[3d-15] + @[remotion-01]\n片尾"
        let text = AgentPresetText(draft)
        let storage = text.attributed()
        #expect(storage.string == "🎥 \u{fffc} + \u{fffc}\n片尾")
        let restored = AgentPresetText(storage)
        #expect(restored.text == draft)
        #expect(restored.mentions.map { $0.preset.id } == ["3d-15", "remotion-01"])
        for mention in text.mentions {
            let chip = text.displayRange(mention.range)
            #expect(chip.length == 1)
            #expect(restored.draftRange(chip) == mention.range)
            #expect(AgentPresetText(storage.attributedSubstring(from: chip)).text == mention.preset.token)
        }
        let caret = NSRange(location: storage.length, length: 0)
        #expect(restored.draftRange(caret) == NSRange(location: draft.utf16.count, length: 0))
    }
}

/// Capture the provider's actual inputs without starting a CLI or a network request.
private nonisolated struct PresetTestClient: AgentClient {
    let id: AgentClientID = "preset-test"
    let displayName = "Preset test"
    let provider: AgentProvider = .claudeCode
    let capabilities: AgentCapabilities = [.attachments]
    let capture: AsyncStream<AgentSendRequest>.Continuation

    func send(_ request: AgentSendRequest) -> AsyncStream<AgentEvent> {
        capture.yield(request)
        return AsyncStream { stream in
            stream.yield(.turnStarted(turnID: request.turnID))
            stream.yield(.turnEnded(TurnResult()))
            stream.finish()
        }
    }

    func cancel(turn: UUID) async {}
}
