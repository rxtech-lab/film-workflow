#if DEBUG
import AppKit
import ScreenCaptureKit
import SwiftUI
import Testing
@testable import film_workflow

/// Exercise the real SwiftUI controls with a local picture, without activating
/// the test app, capturing another window or requiring a streaming account.
@MainActor
struct BroadcastViewTests {
    @Test func webRTCOutputSheet() async throws {
        NSApp.accessibilitySetValue(true, forAttribute: .init(rawValue: "AXEnhancedUserInterface"))
        var settings = BroadcastOutputSettings()
        settings.destination = .webRTC
        settings.mode = .stream
        let pair = try WHIPDestination(url: "https://media.example/live/whip", token: "test-token")
        try BroadcastKeychain.save(String(decoding: JSONEncoder().encode(pair), as: UTF8.self), account: settings.keyAccount)
        defer { TestCredentials.shared?[.stream(settings.keyAccount)] = nil }
        let window = host(Color.clear.sheet(isPresented: .constant(true)) {
            BroadcastOutputSheet(outputs: BroadcastOutputs(), settings: .constant(settings), ready: { true })
        }, width: 900, height: 720)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(850))
        let sheet = try #require(window.attachedSheet)
        let view = try #require(sheet.contentView)
        let fields = hostedAccessibilityDescendants(view)
        for id in ["broadcast.whip.url", "broadcast.whip.token"] {
            #expect(fields.contains { $0.accessibilityIdentifier() == id })
        }
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        Attachment.record(try #require(bitmap.representation(using: .png, properties: [:])), named: "WHIP-Mac.png")
        try await snapshotDesk(sheet, name: "WHIP-Mac")
    }

    @Test func hostedDesk() async throws {
        NSApp.accessibilitySetValue(true, forAttribute: .init(rawValue: "AXEnhancedUserInterface"))
        let picker = host(WelcomeWindowView(), width: 790, height: 472)
        defer { picker.close() }
        try await settle()
        let ids = hostedAccessibilityDescendants(picker.contentView as Any).compactMap { $0.accessibilityIdentifier() }
        for mode in ["video", "streaming", "open"] { #expect(ids.contains("new-film.\(mode)")) }
        try snapshot(picker, name: "picker")
        picker.orderOut(nil)

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let document = try ProjectDocument.create(at: folder.appendingPathComponent("Summit Cup.flowcycut"), mode: .streaming)
        let show = try BroadcastUITestFixture.makeShow(in: document)
        try show.save(to: document.storage.packageURL)
        let window = host(BroadcastDeskView(document: document), width: 1340, height: 840, toolbar: true)
        defer { window.close() }
        try await settle()
        let desk = try #require(document.broadcastDesk)
        #expect(!desk.running && !desk.outputs.isActive && desk.director.paused)
        let controls = hostedAccessibilityDescendants(window.contentView as Any)
        #expect(!controls.contains { $0.accessibilityIdentifier() == "broadcast.director.output" })
        #expect(DirectorPermission.allCases == [.change, .generate])
        try press("broadcast.preview", in: window)
        for _ in 0..<100 where !desk.canTake || desk.editImage == nil {
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(desk.running && desk.canTake)
        try await settle()
        try press("broadcast.take", in: window)
        try await settle()
        #expect(desk.program == show.scenes[0])
        try press("Close-up", in: window)
        try await settle()
        try press("broadcast.take", in: window)
        try await settle()
        #expect(desk.program == show.scenes[1])
        try press("broadcast.graphic.preview", in: window)
        try await Task.sleep(for: .milliseconds(750))
        #expect(desk.edited == show.scenes[1])
        #expect(desk.previewGraphics == [show.staged[0].id])
        #expect(desk.liveOverlays.isEmpty)
        try press("broadcast.graphic.preview", in: window)
        try await settle()
        #expect(desk.previewGraphics.isEmpty && desk.liveOverlays.isEmpty)
        try press("broadcast.graphic.preview", in: window)
        desk.director.set(.generate, true)
        desk.director.set(.change, true)
        try await Task.sleep(for: .milliseconds(750))
        #expect(desk.previewGraphics == [show.staged[0].id] && desk.liveOverlays.isEmpty)
        try press("broadcast.graphic.transform", in: window)
        try await Task.sleep(for: .milliseconds(650))
        let placement = try #require(window.attachedSheet)
        let fields = hostedAccessibilityDescendants(placement.contentView as Any)
        #expect(fields.contains { $0.accessibilityIdentifier() == "broadcast.layer.rotation" })
        try await snapshotDesk(window, name: "placement")
        try snapshot(placement, name: "controls")
        try press("Cancel", in: placement)
        try await Task.sleep(for: .milliseconds(500))
        try await snapshotDesk(window, name: "desk")
        try press("broadcast.take", in: window)
        try await Task.sleep(for: .milliseconds(750))
        #expect(desk.show.lastCut == show.scenes[1])
        #expect(desk.liveOverlays == [show.staged[0]])
        #expect(desk.program == desk.preview)
        try await snapshotDesk(window, name: "desk-taken")
        var second = show.staged[0].copy()
        second.name = "Final score"
        second.locator = try document.storage.saveImage(BroadcastGraphics.namePlate("Final score  2–1"), fileExtension: "png")
        desk.stage(second, select: true)
        var layer = try #require(desk.currentLayer)
        layer.frame = CGRect(x: 0.57, y: 0.13, width: 0.36, height: 0.16)
        layer.angle = -12
        layer.layerOpacity = 0.72
        desk.setLayer(layer)
        var hidden = second.copy()
        hidden.name = "Next match"
        desk.stage(hidden, select: false)
        try await Task.sleep(for: .milliseconds(750))
        #expect(desk.liveOverlays == [show.staged[0]])
        try await snapshotDesk(window, name: "layers")
        try press("broadcast.take", in: window)
        try await Task.sleep(for: .milliseconds(750))
        #expect(desk.liveOverlays == [show.staged[0], layer])
        try await snapshotDesk(window, name: "layers-taken")
        // A layer can hang over the frame, and the bar below Preview brings it back.
        var outside = layer
        outside.angle = 0
        outside.frame = CGRect(x: -0.18, y: 0.7, width: 0.72, height: 0.5)
        desk.setLayer(outside)
        try await Task.sleep(for: .milliseconds(750))
        #expect(desk.currentLayer == outside && desk.liveOverlays == [show.staged[0], layer])
        try await snapshotDesk(window, name: "layers-outside")
        try press("broadcast.graphic.center", in: window)
        try await settle()
        #expect(desk.currentLayer?.frame == BroadcastPlacement.centered(outside.frame))
        try press("Clear Preview", in: window)
        try await settle()
        #expect(desk.previewGraphics.isEmpty && desk.liveOverlays.count == 2)
        try press("broadcast.take", in: window)
        try await settle()
        #expect(desk.liveOverlays.isEmpty)
        for (title, name) in [("Add to Staged Graphics", "graphic"), ("Outputs…", "outputs"), ("Director Settings", "director")] {
            try press(title, in: window)
            try await Task.sleep(for: .milliseconds(700))
            let sheet = try #require(window.attachedSheet)
            if name == "graphic" {
                let fields = hostedAccessibilityDescendants(sheet.contentView as Any)
                #expect(fields.contains { $0.accessibilityIdentifier() == "broadcast.graphic.brief" })
            }
            try snapshot(sheet, name: name)
            try press("Cancel", in: sheet)
            try await Task.sleep(for: .milliseconds(500))
            #expect(window.attachedSheet == nil)
        }
        try press("broadcast.director.activity", in: window)
        try await Task.sleep(for: .milliseconds(700))
        let popover = try #require(window.childWindows?.first)
        let shown = hostedAccessibilityDescendants(popover.contentView as Any).compactMap { $0.accessibilityLabel() }
        #expect(shown.contains("Choose Agent…"))
        try snapshot(popover, name: "activity")
        popover.close()
        try press("broadcast.preview", in: window)
        try await settle()
        #expect(!desk.running && !desk.outputs.isActive)
        await document.close()
    }

    /// Sound, a camera-sized inset and a graphic that is still being written, all at once.
    @Test func mixerAndLiveSketch() async throws {
        NSApp.accessibilitySetValue(true, forAttribute: .init(rawValue: "AXEnhancedUserInterface"))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let document = try ProjectDocument.create(at: folder.appendingPathComponent("Summit Cup.flowcycut"), mode: .streaming)
        var show = try BroadcastUITestFixture.makeShow(in: document)
        // Neither application runs, so nothing is captured and no permission is asked for.
        let voice = BroadcastSource(name: "Host", kind: .gameAudio, locator: "test.host")
        var game = BroadcastSource(name: "Game", kind: .gameAudio, locator: "test.game")
        game.volume = 0.5
        var inset = show.scenes[1].sources[0].copy()
        inset.name = "Camera"
        inset.frame = CGRect(x: 0.66, y: 0.62, width: 0.3, height: 0.3)
        show.scenes[0].sources += [inset, voice, game]
        show.lastCut = show.scenes[0]
        try show.save(to: document.storage.packageURL)
        let desk = BroadcastDesk(document: document, agent: DirectorAgent(client: SlowClient(BroadcastEditingTests.drawing)))
        let window = host(BroadcastDeskView(document: document, desk: desk), width: 1340, height: 840, toolbar: true)
        defer { window.close() }
        desk.start()
        desk.chooseLayer(inset.id)
        for _ in 0..<100 where desk.editImage == nil { try await settle() }
        let ids = hostedAccessibilityDescendants(window.contentView as Any).compactMap { $0.accessibilityIdentifier() }
        for id in ["broadcast.audio.fader", "broadcast.audio.program", "broadcast.graphic.opacity"] { #expect(ids.contains(id), "\(id)") }
        // Muting is heard at once, without a take.
        try press("broadcast.audio.mute", in: window)
        try await settle()
        #expect(desk.show.lastCut?.sources.filter { !$0.isVisible }.map(\.id) == [voice.id])
        try press("Unmute", in: window)
        try await settle()
        #expect(desk.show.lastCut == desk.edited && desk.audioChannels.allSatisfy(\.onProgram))

        desk.prepare(name: "Preparing Teams…") { progress in
            try await desk.draw("Teams", style: .remotion(brief: "Three teams"), progress: progress)
        } accept: { desk.stage($0, select: true) }
        for _ in 0..<200 where desk.sketch?.isVisible != true { try await Task.sleep(for: .milliseconds(25)) }
        try await Task.sleep(for: .milliseconds(1200))
        #expect(desk.sketch?.isVisible == true)
        // Stand in for the two inputs, whose meters are silent here.
        let feed = Task {
            for step in 0..<400 {
                var peaks = BroadcastPeaks(left: 0.42, right: 0.31)
                peaks.inputs = [BroadcastInputKey(voice): 0.4, BroadcastInputKey(game): 0.9]
                desk.levels.update(peaks, at: Double(step))
                try await Task.sleep(for: .milliseconds(4))
            }
        }
        try await settle()
        try await snapshotDesk(window, name: "mixer")
        feed.cancel()
        desk.cancelPreparation()
        for _ in 0..<40 where desk.sketch != nil { try await Task.sleep(for: .milliseconds(25)) }
        #expect(desk.sketch == nil && desk.show.staged.count == 1)
        // The smallest window, with a full mixer and with a single input.
        window.setContentSize(CGSize(width: 1100, height: 720))
        desk.editScene { $0.sources.append(BroadcastSource(name: "Music", kind: .gameAudio, locator: "test.music")) }
        try await settle()
        #expect(desk.audioChannels.count == 3)
        try await snapshotDesk(window, name: "compact")
        desk.editScene { $0.sources.removeAll { $0.kind.isAudio && $0.id != voice.id } }
        desk.show.lastCut = desk.edited
        try await settle()
        #expect(desk.audioChannels.count == 1)
        try await snapshotDesk(window, name: "compact-single")
        await desk.close()
        await document.close()
    }

    @Test func audienceAndDesignViews() async throws {
        NSApp.accessibilitySetValue(true, forAttribute: .init(rawValue: "AXEnhancedUserInterface"))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let document = try ProjectDocument.create(at: folder.appendingPathComponent("Summit Cup.flowcycut"), mode: .streaming)
        let app = LiveApp(id: "11111111-2222-3333", code: "abcd2345", url: "https://cut.flowcy.dev/live/abcd2345", title: "Next map", status: .open,
                          fields: LiveAppDraft.vote("Which map next?", options: ["Harbor", "Canyon", "Glacier"])!.fields
                              + [.init(id: "note", kind: .text, label: "Say hi")])
        let api = LiveAppAPI(send: { method, _, _ in
            method == "GET" ? Data(#"{"messages":[{"fieldId":"note","text":"Hello from Osaka","at":"2026-12-31T21:45:09.932Z"}]}"#.utf8)
                : try JSONEncoder().encode(["app": app])
        }, fetch: { _ in try JSONEncoder().encode(app.sample) })
        let desk = BroadcastDesk(document: document, agent: DirectorAgent(triage: { _ in
            .init(action: .ask, name: "Which team is on the left?", detail: "", options: ["Red", "Blue"])
        }), apps: api)
        desk.open()
        _ = try await desk.publish(.vote("Which map next?", options: ["Harbor", "Canyon", "Glacier"])!)
        #expect(desk.show.staged.count == 2)

        func check<V: View>(_ name: String, _ view: V, width: CGFloat, height: CGFloat, expects: [String],
                            press button: String? = nil, wait: Double = 0.7) async throws {
            let window = host(view, width: width, height: height)
            defer { window.close() }
            try await Task.sleep(for: .seconds(wait))
            if let button {
                try press(button, in: window)
                try await Task.sleep(for: .seconds(wait))
            }
            let elements = hostedAccessibilityDescendants(window.contentView as Any)
            let found = elements.compactMap { $0.accessibilityIdentifier() } + elements.compactMap { $0.accessibilityLabel() }
            for id in expects { #expect(found.contains(id), "\(name) misses \(id)") }
            try snapshot(window, name: name)
        }
        // A new app opens by itself, with its link and code.
        try await check("audience", LiveAppList(desk: desk) {}, width: 380, height: 760, expects: ["broadcast.audience.copy"])
        try await check("newapp", DeskSheet.newApp.view(desk), width: 520, height: 460, expects: ["broadcast.audience.question"])
        try await check("combine", DeskSheet.combine.view(desk), width: 520, height: 440, expects: ["Combine"])
        let field = try #require(app.fields.last)
        try await check("messages", NavigationStack { LiveAppMessages(desk: desk, app: app, field: field) }, width: 380, height: 300, expects: [])
        let question = try #require(DirectorQuestion("Which team is on the left?", options: ["Red", "Blue"]))
        try await check("question", DirectorQuestionView(desk: desk, question: question) {}, width: 340, height: 260,
                        expects: ["broadcast.director.answer", "broadcast.director.skip", "Red", "Blue"])
        let title = try await BroadcastGraphics.prepare("Maya Chen", animated: false, in: document)
        desk.stage(title, select: false)
        // Done is in the sheet's own bar, so this one is presented like in the desk.
        let window = host(Color.clear.sheet(isPresented: .constant(true)) { GraphicEditor(desk: desk, graphic: title) }, width: 1300, height: 900)
        defer { window.close() }
        try await Task.sleep(for: .seconds(3))
        let sheet = try #require(window.attachedSheet)
        let ids = hostedAccessibilityDescendants(sheet.contentView as Any).compactMap { $0.accessibilityIdentifier() }
        #expect(ids.contains("editor-canvas"))
        try snapshot(sheet, name: "editor")
        try press("Done", in: sheet)
        await desk.close()
        await document.close()
    }

    private func settle() async throws { try await Task.sleep(for: .milliseconds(250)) }

    /// The desk keeps its preview and output controls in the window toolbar,
    /// which only exists in a titled window that bridges it from SwiftUI.
    private func host<V: View>(_ view: V, width: CGFloat, height: CGFloat, toolbar: Bool = false) -> NSWindow {
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: width, height: height),
                              styleMask: toolbar ? [.titled, .fullSizeContentView] : [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let content = NSHostingView(rootView: view.background(Color(nsColor: .windowBackgroundColor)))
        if toolbar { content.sceneBridgingOptions = [.toolbars] }
        window.contentView = content
        window.orderBack(nil)
        return window
    }

    private func press(_ name: String, in window: NSWindow) throws {
        var elements = hostedAccessibilityDescendants(window.contentView as Any)
        // Toolbar items live outside the content view, each in its own hosting view.
        for item in window.toolbar?.items ?? [] {
            func collect(_ view: NSView) {
                elements += hostedAccessibilityDescendants(view)
                view.subviews.forEach(collect)
            }
            if let view = item.view { collect(view) }
        }
        let matches = elements.filter { $0.accessibilityIdentifier() == name || $0.accessibilityLabel() == name }
        try #require(!matches.isEmpty, "Missing \(name) in \(elements.compactMap { $0.accessibilityLabel() })")
        try #require(matches.contains { $0.accessibilityPerformPress() },
                     "\(name) can't be pressed: \(matches.map { type(of: $0.object) }), toolbar: \((window.toolbar?.items ?? []).map { ($0.itemIdentifier.rawValue, $0.view.map { "\(type(of: $0))" } ?? "no view", $0.label, $0.action?.description ?? "-") })")
    }

    // The view bitmap omits the glass controls and toolbar between and above the monitors.
    private func snapshotDesk(_ window: NSWindow, name: String) async throws {
        guard let folder = ProcessInfo.processInfo.environment["RX_BROADCAST_CAPTURE"] else { return }
        let content = try await SCShareableContent.currentProcess
        let target = try #require(content.windows.first { $0.windowID == window.windowNumber })
        let config = SCStreamConfiguration()
        config.width = Int(window.frame.width * window.backingScaleFactor)
        config.height = Int(window.frame.height * window.backingScaleFactor)
        config.ignoreShadowsSingleWindow = true
        config.showsCursor = false
        let image = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: target),
                                                               configuration: config)
        let data = try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        try data.write(to: URL(fileURLWithPath: folder).appendingPathComponent("\(name).png"))
    }

    private func snapshot(_ window: NSWindow, name: String) throws {
        guard let folder = ProcessInfo.processInfo.environment["RX_BROADCAST_CAPTURE"] else { return }
        let view = try #require(window.contentView)
        view.layoutSubtreeIfNeeded()
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let data = try #require(bitmap.representation(using: .png, properties: [:]))
        try data.write(to: URL(fileURLWithPath: folder).appendingPathComponent("\(name).png"))
    }
}
#endif
