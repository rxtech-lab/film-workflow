#if DEBUG
import AppKit
import SwiftUI
import Testing
@testable import film_workflow

/// Exercise the real SwiftUI controls with a local picture, without activating
/// the test app, capturing another window or requiring a streaming account.
@MainActor
struct BroadcastViewTests {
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
        func outputPicker(_ view: NSView) -> NSSegmentedControl? {
            if let picker = view as? NSSegmentedControl, picker.segmentCount == 2,
               picker.label(forSegment: 1) == "Update stream" { return picker }
            return view.subviews.lazy.compactMap(outputPicker).first
        }
        let content = try #require(window.contentView)
        let output = try #require(outputPicker(content))
        #expect(output.label(forSegment: 0) == "Preview only" && output.selectedSegment == 0)
        output.selectedSegment = 1
        #expect(output.sendAction(output.action, to: output.target))
        try await settle()
        #expect(desk.director.updatesStreamDirectly)
        output.selectedSegment = 0
        #expect(output.sendAction(output.action, to: output.target))
        try await settle()
        #expect(!desk.director.updatesStreamDirectly)
        try press("broadcast.preview", in: window)
        for _ in 0..<100 where !desk.ready(desk.edited) || desk.editImage == nil {
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(desk.running && desk.ready(desk.edited))
        try await settle()
        try press("broadcast.take", in: window)
        try await settle()
        #expect(desk.program == show.scenes[0])
        try press("Close-up", in: window)
        try await settle()
        try press("broadcast.graphic.preview", in: window)
        try await Task.sleep(for: .milliseconds(750))
        #expect(desk.edited == show.scenes[1])
        #expect(desk.previewGraphic == show.staged[0].id)
        #expect(desk.liveOverlay == nil)
        desk.chooseLayer(nil)
        desk.director.set(.generate, true)
        desk.director.set(.show, true)
        desk.director.resume()
        desk.hear("Show graphic Alex Rivera")
        try await settle()
        #expect(desk.previewGraphic == show.staged[0].id && desk.liveOverlay == nil)
        try snapshot(window, name: "desk")
        desk.director.pause()
        try press("Show on air", in: window)
        try await settle()
        #expect(desk.liveOverlay == show.staged[0])
        try press("Dismiss", in: window)
        try await settle()
        #expect(desk.liveOverlay == nil)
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
