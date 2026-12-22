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
        let document = try ProjectDocument.create(at: folder.appendingPathComponent("Summit Cup.rxfilmstudio"), mode: .streaming)
        let show = try BroadcastUITestFixture.makeShow(in: document)
        try show.save(to: document.storage.packageURL)
        let window = host(BroadcastDeskView(document: document), width: 1340, height: 840)
        defer { window.close() }
        try await settle()
        let desk = try #require(document.broadcastDesk)
        #expect(!desk.running && !desk.outputs.isActive && desk.director.paused)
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
        try snapshot(window, name: "desk")
        try press("Show on air", in: window)
        try await settle()
        #expect(desk.liveOverlay == show.staged[0])
        try press("Dismiss", in: window)
        try await settle()
        #expect(desk.liveOverlay == nil)
        for (title, name) in [("Outputs…", "outputs"), ("Director Settings", "director")] {
            try press(title, in: window)
            try await Task.sleep(for: .milliseconds(700))
            let sheet = try #require(window.attachedSheet)
            try snapshot(sheet, name: name)
            try press("Cancel", in: sheet)
            try await Task.sleep(for: .milliseconds(500))
            #expect(window.attachedSheet == nil)
        }
        try press("broadcast.preview", in: window)
        try await settle()
        #expect(!desk.running && !desk.outputs.isActive)
        await document.close()
    }

    private func settle() async throws { try await Task.sleep(for: .milliseconds(250)) }

    private func host<V: View>(_ view: V, width: CGFloat, height: CGFloat) -> NSWindow {
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: width, height: height),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view.background(Color(nsColor: .windowBackgroundColor)))
        window.orderBack(nil)
        return window
    }

    private func press(_ name: String, in window: NSWindow) throws {
        let elements = hostedAccessibilityDescendants(window.contentView as Any)
        let button = try #require(elements.first {
            $0.accessibilityIdentifier() == name || $0.accessibilityLabel() == name
        }, "Missing \(name) in \(elements.compactMap { $0.accessibilityLabel() })")
        try #require(button.accessibilityPerformPress())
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
