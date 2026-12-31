import AppKit
import MotionCore
import MotionSwiftUI
import SwiftUI
import Testing

@testable import film_workflow

@Suite("First-launch setup")
@MainActor
struct SetupTests {
    private func withDefaults(_ body: (UserDefaults) throws -> Void) throws {
        let suite = "SetupTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try body(defaults)
    }

    @Test("A new user sees setup until they finish it")
    func firstRun() throws {
        try withDefaults { defaults in
            var finished = 0
            let store = SetupStore(defaults: defaults, isExistingUser: false, automaticallyPresents: true) { finished += 1 }
            #expect(store.isActive)
            #expect(store.step == .hello)
            // Quitting halfway is not finishing.
            #expect(SetupStore(defaults: defaults, isExistingUser: false, automaticallyPresents: true).isActive)

            store.finish()
            #expect(!store.isActive)
            #expect(finished == 1)
            #expect(!SetupStore(defaults: defaults, isExistingUser: false, automaticallyPresents: true).isActive)

            // Replaying it from the menu must not hide unread What's New cards.
            store.step = .video
            store.restart()
            #expect(store.isActive)
            #expect(store.step == .hello)
            store.finish()
            #expect(finished == 1)
        }
    }

    @Test("Someone updating the app is not sent through setup")
    func existingUser() throws {
        try withDefaults { defaults in
            #expect(!SetupStore(defaults: defaults, isExistingUser: true, automaticallyPresents: true).isActive)
            #expect(!SetupStore(defaults: defaults, isExistingUser: false, automaticallyPresents: false).isActive)
        }
    }

    @Test func stepsRunInOrder() {
        #expect(SetupStep.hello.previous == nil)
        #expect(SetupStep.hello.next == .account)
        #expect(SetupStep.video.next == nil)
        #expect(SetupStep.video.previous == .buttons)
    }

    @Test("Both welcome sheets render their own localized MotionSwift scenes")
    func clips() async throws {
        let labels = [
            "hello": "A trip to the moon", "account": "You’re signed in", "agent": "Next",
            "buttons": "Play", "video": "Make My Video", "broadcast-hello": "Hello, world",
            "broadcast-camera": "Your camera is on", "broadcast-microphone": "Your microphone is on",
            "broadcast-ready": "Show Me",
        ]
        func contains(_ text: String, in node: RenderNode) -> Bool {
            node.text == text || node.children.contains { contains(text, in: $0) }
        }
        let names = SetupStep.allCases.map(\.rawValue) + DeskWelcomeStep.allCases.map(\.clip)
        for language in ["en", "zh-Hans", "zh-Hant-HK", "zh-Hant-TW", "ja"] {
            let url = try #require(Bundle.main.url(forResource: language, withExtension: "lproj"))
            let bundle = try #require(Bundle(url: url))
            for name in names {
                let player = try await SetupClipProject.player(for: name, language: language)
                #expect(player.composition?.id == name)
                #expect(player.loops && player.isMuted)
                let start = try await player.render(frame: SetupClipProject.posterFrame)
                let later = try await player.render(frame: 120)
                #expect(start.image.width == 1520 && start.image.height == 648)
                #expect(start.tree != later.tree, "No animation in \(name) (\(language))")
                let key = try #require(labels[name])
                let label = bundle.localizedString(forKey: key, value: nil, table: nil)
                if language != "en" { #expect(label != key) }
                if name == SetupStep.hello.rawValue { #expect(contains(label, in: start.tree)) }
                #expect(contains(label, in: later.tree), "Missing \(label) in \(name) (\(language))")
            }
        }
    }

    @Test("The welcome clip pauses on its current frame and resumes animating")
    func playback() async throws {
        NSApp.accessibilitySetValue(true, forAttribute: .init(rawValue: "AXEnhancedUserInterface"))
        // The host in the streaming preview moves throughout the clip, including between clicks.
        let view = NSHostingView(rootView: SetupClip(name: DeskWelcomeStep.ready.clip, description: "Show Me")
            .frame(width: 760, height: 324))
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: view.fittingSize),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = view
        window.orderBack(nil)

        func button() -> HostedAccessibilityElement? {
            hostedAccessibilityDescendants(view).first { $0.accessibilityIdentifier() == "setup.clip.playback" }
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while button() == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        let control = try #require(button())
        if control.accessibilityLabel() == String(localized: "Pause") {
            try #require(control.accessibilityPerformPress())
        }
        try await Task.sleep(for: .milliseconds(250))
        #expect(button()?.accessibilityLabel() == String(localized: "Play"))
        let paused = try snapshot(view)
        try await Task.sleep(for: .milliseconds(200))
        #expect(try snapshot(view) == paused)
        try #require(button()?.accessibilityPerformPress() == true)
        try await Task.sleep(for: .milliseconds(400))
        #expect(button()?.accessibilityLabel() == String(localized: "Pause"))
        let playing = try snapshot(view)
        try await Task.sleep(for: .milliseconds(300))
        #expect(try snapshot(view) != playing)
        if let directory = ProcessInfo.processInfo.environment["FLOWCYCUT_LOCALIZATION_CAPTURE"] {
            try await Task.sleep(for: .seconds(3.5))
            try snapshot(view).write(to: URL(fileURLWithPath: directory).appendingPathComponent("broadcast-ready.png"))
        }
    }

    @Test("A first film never replaces an earlier one")
    func filmNames() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        func name(_ idea: String) -> String { FirstFilm.availableURL(for: idea, in: directory).lastPathComponent }
        let ext = ProjectStorage.packageExtension

        #expect(name("A trip to the moon") == "A trip to the moon.\(ext)")
        for file in ["A trip to the moon.\(ext)", "A trip to the moon 2.\(ext)"] {
            try FileManager.default.createDirectory(at: directory.appendingPathComponent(file), withIntermediateDirectories: false)
        }
        #expect(name("A trip to the moon") == "A trip to the moon 3.\(ext)")
        #expect(name("cats/dogs\nand: birds?") == "cats-dogs-and- birds-.\(ext)")
        #expect(name("...") == "\(String(localized: "Untitled Film")).\(ext)")
        #expect(name(String(repeating: "a", count: 200)) == "\(String(repeating: "a", count: 40)).\(ext)")
        #expect(FirstFilm.availableURL(for: "../../escape", in: directory).deletingLastPathComponent().path == directory.path)
    }

    @Test("Making the first video creates a film and asks the agent about that film")
    func firstVideo() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var asked: (title: String, instruction: String, document: ProjectDocument)?
        let url = try FirstFilm.make("A trip to the moon", in: directory) { asked = ($0, $1, $2) }

        let document = try #require(ProjectDocumentController.shared.document(for: url))
        #expect(url.lastPathComponent == "A trip to the moon.\(ProjectStorage.packageExtension)")
        #expect(FileManager.default.fileExists(atPath: url.path))
        #expect(document.metadata.mode == .video)
        #expect(asked?.document === document)
        #expect(asked?.title == "A trip to the moon")
        #expect(asked?.instruction.contains("A trip to the moon") == true)
        await ProjectDocumentController.shared.close(document)
    }

    @Test("The agent is asked for the idea and nothing that costs generation credits")
    func instruction() {
        let text = FirstFilm.instruction(for: "Robots")
        #expect(text.contains("Robots"))
        #expect(text.contains("Remotion"))
    }

    @Test("Flowcy always ends up with a chat model it offers")
    func flowcyModel() {
        func model(_ id: String, isDefault: Bool? = nil) -> PickableModel {
            PickableModel(id: id, provider: "p", displayName: id, capability: "chat", estimate: nil, isDefault: isDefault)
        }
        let models = [model("a"), model("b", isDefault: true)]
        #expect(SetupModel.pick(from: models, saved: "") == "b")
        #expect(SetupModel.pick(from: models, saved: "a") == "a")
        #expect(SetupModel.pick(from: models, saved: "retired") == "b")
        #expect(SetupModel.pick(from: [model("a")], saved: "") == "a")
        #expect(SetupModel.pick(from: [], saved: "a") == nil)
    }

    @Test("The model menu always has a row for the current choice")
    func modelOptions() {
        let flowcy = [PickableModel(id: "a", provider: "p", displayName: "A", capability: "chat", estimate: nil, isDefault: true),
                      PickableModel(id: "b", provider: "p", displayName: "B", capability: "chat", estimate: nil)]
        #expect(SetupModel.options(flowcy: flowcy).map(\.id) == ["a", "b"])
        #expect(SetupModel.options(flowcy: flowcy)[0].name != "A")
        #expect(SetupModel.options(flowcy: flowcy)[1].name == "B")

        let claude = AgentModelCatalog.claudeModels
        #expect(SetupModel.options(for: claude, saved: "").map(\.id) == [""] + claude.map(\.id))
        #expect(SetupModel.options(for: claude, saved: claude[0].id).count == claude.count + 1)
        #expect(SetupModel.options(for: claude, saved: "retired").map(\.id).prefix(2) == ["", "retired"])
    }

    @Test("Each agent's model is saved to its own setting")
    func saveModel() throws {
        // Unit tests keep these values in memory, not in the Keychain.
        try #require(TestCredentials.shared != nil)
        let before = try AppConfig.loadFromKeychain()
        defer { try? before.saveToKeychain() }
        try SetupModel.save("opus", for: .claudeCode)
        try SetupModel.save("gpt-test", for: .codex)
        try SetupModel.save("", for: .claudeCode)
        let config = try AppConfig.loadFromKeychain()
        #expect(config.claudeCodeModel == "")
        #expect(config.codexModel == "gpt-test")
        #expect(config.subscriptionChatModel == before.subscriptionChatModel)
    }

    /// Set FLOWCYCUT_LOCALIZATION_CAPTURE to a folder to save what each step
    /// draws, including the current MotionSwift frame.
    @Test("Every step fits its window", arguments: SetupStep.allCases, [NSAppearance.Name.aqua, .darkAqua])
    func layout(step: SetupStep, appearance: NSAppearance.Name) async throws {
        let suite = "SetupTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = SetupStore(defaults: defaults, isExistingUser: false, automaticallyPresents: true)
        store.step = step
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 760, height: 664),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance)
        defer { window.close() }
        let view = NSHostingView(rootView: SetupView(setup: store, agent: .claudeCode))
        window.contentView = view
        window.orderBack(nil)
        try await Task.sleep(for: .milliseconds(400))
        view.layoutSubtreeIfNeeded()
        #expect(view.fittingSize == CGSize(width: 760, height: 664))
        guard let directory = ProcessInfo.processInfo.environment["FLOWCYCUT_LOCALIZATION_CAPTURE"] else { return }
        // Let the opening fade and cursor movement finish before capturing the localized labels.
        try await Task.sleep(for: .seconds(step == .hello ? 6 : 1.6))
        let language = Bundle.main.preferredLocalizations.first ?? "en"
        try snapshot(view).write(to: URL(fileURLWithPath: directory)
            .appendingPathComponent("setup-\(step.rawValue)-\(language)-\(appearance == .aqua ? "light" : "dark").png"))
    }

    private func snapshot(_ view: NSView) throws -> Data {
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        return try #require(bitmap.representation(using: .png, properties: [:]))
    }
}
