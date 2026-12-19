import AppKit
import SwiftData
import SwiftUI
import Testing
import VideoEditorCore

@testable import film_workflow

/// Opt-in test for a self-contained, short .blend scene. Only edits a private
/// copy and uses the same workspace, editor and render button as a film window.
@Suite("Blender in the editor", .enabled(if: ProcessInfo.processInfo.environment["BLENDER_UI_TEST_SCENE"] != nil))
@MainActor
struct BlenderEditorIntegrationTests {
    private func snapshot(_ view: NSView, name: String) throws {
        guard let directory = ProcessInfo.processInfo.environment["BLENDER_UI_TEST_SCREENSHOTS"] else { return }
        view.layoutSubtreeIfNeeded()
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let data = try #require(bitmap.representation(using: .png, properties: [:]))
        try data.write(to: URL(filePath: directory).appending(path: name + ".png"))
    }

    // The File tab action spans the footer of the rightmost editor column.
    // Send a real click even when the split view exposes no AX children.
    private func clickRender(in window: NSWindow, host: NSView) throws {
        func inspector(_ view: NSView) -> NSView? {
            if let split = view as? NSSplitView, split.isVertical, split.arrangedSubviews.count == 3 {
                return split.arrangedSubviews.last
            }
            return view.subviews.lazy.compactMap(inspector).first
        }
        let column = try #require(inspector(host))
        let rect = column.convert(column.bounds, to: nil)
        let point = NSPoint(x: rect.midX, y: rect.minY + 26)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0))
            window.sendEvent(event)
        }
    }

    private func wait(seconds: Int = 30, until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        try #require(condition())
    }

    @Test("Render from the File tab, view a linked clip, then change the source and cancel a replacement")
    func editor() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["BLENDER_UI_TEST_SCENE"])
        let file = URL(filePath: path)
        let root = file.deletingLastPathComponent().appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: file.lastPathComponent)
        try FileManager.default.copyItem(at: file, to: source)
        let document = try ProjectDocument.create(at: root.appending(path: "Review.rxfilmstudio"))
        let context = document.container.mainContext
        let workspace = document.blender
        let asset = try await MediaImporter.importCopy(url: source, kind: .video,
            name: file.deletingPathExtension().lastPathComponent, groupID: nil, storage: document.storage, context: context)
        let sequence = SequenceProject(name: "Opening")
        context.insert(sequence)
        try context.save()
        let state = EditorWindowState()
        state.select(asset.libraryItemID)
        state.inspectorTabID = InspectorTabResolver.settingsTabID
        let editor = EditorWindowView(document: document, state: state)
            .modelContainer(document.container)
            .environment(\.projectDocument, document)
            .environment(\.projectStorage, document.storage)
            .environment(AgentController.shared)
        let host = NSHostingView(rootView: editor)
        let size = NSSize(width: 1440, height: 880)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.setContentSize(size)
        window.makeKeyAndOrderFront(nil)
        defer { workspace.cancel(); window.close() }
        try await wait { asset.blenderLink?.scene != nil && workspace.inspecting == nil }
        try #require(!asset.canDrag)
        try await Task.sleep(for: .milliseconds(500))
        try snapshot(host, name: "linked")
        try clickRender(in: window, host: host)
        try await wait(seconds: 5) { workspace.job != nil }
        try await wait { workspace.job?.preview != nil && window.attachedSheet != nil }
        try await wait { (workspace.job?.progress?.fraction ?? 0) > 0.20 }
        let sheet = try #require(window.attachedSheet?.contentView)
        try snapshot(sheet, name: "rendering")
        workspace.progressVisible = false
        try await wait(seconds: 210) { workspace.job == nil }
        let previous = try #require(asset.resolveURL())
        try #require(asset.canDrag)
        let clip = Clip(source: asset.dragItem.source, start: 0, duration: asset.durationSeconds, sourceDuration: asset.durationSeconds)
        sequence.timeline = Timeline(width: asset.width, height: asset.height, fps: 24, tracks: [
            Track(kind: .video, name: "V1", clips: [clip]), Track(kind: .audio, name: "A1"), Track(kind: .audio, name: "A2")
        ])
        try context.save()
        state.selectedClipID = clip.id
        try await Task.sleep(for: .seconds(1))
        state.playhead = min(2, asset.durationSeconds / 2)
        try await Task.sleep(for: .seconds(1))
        try snapshot(host, name: "ready")
        state.inspectorTabID = InspectorTabResolver.clipTabID
        try await Task.sleep(for: .milliseconds(500))
        try snapshot(host, name: "clip")
        state.inspectorTabID = InspectorTabResolver.settingsTabID
        try Data(contentsOf: file).write(to: source, options: .atomic)
        try await wait { workspace.status(asset) == "Source Changed" && workspace.inspecting == nil }
        try await Task.sleep(for: .seconds(1))
        try snapshot(host, name: "source-changed")
        try clickRender(in: window, host: host)
        try await wait { workspace.job?.preview != nil }
        workspace.cancel()
        try await wait { workspace.job == nil }
        #expect(asset.resolveURL() == previous)
        #expect(workspace.status(asset) == "Source Changed")
        AppNavigation.shared.settingsSection = .externalEditors
        let settings = NSHostingView(rootView: SettingsView())
        window.contentView = settings
        window.setContentSize(NSSize(width: 560, height: 660))
        try await Task.sleep(for: .milliseconds(700))
        try snapshot(settings, name: "settings")
        await document.close()
    }
}
