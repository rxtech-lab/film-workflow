import AppKit
import SceneKit
import ScreenCaptureKit
import SwiftUI
import Testing
@testable import film_workflow

@Suite("3D Film camera controls")
@MainActor
struct BlenderCameraControlsTests {
    @Test("The camera viewport tracks held keys, releases focus, looks, pans and zooms")
    func cameraViewport() async throws {
        let scene = BlenderScene(name: "Studio", first: 1, last: 60, step: 1, fpsNumerator: 24,
                                 fpsDenominator: 1, width: 960, height: 540)
        var design = BlenderDesign.starter(scene: scene)
        design.nodes.append(.init(name: "Sphere", kind: .sphere, pose: .init(location: .init(x: -2, y: -1.5)),
                                  color: "#FF855A"))
        design.nodes.append(.init(name: "Cone", kind: .cone, pose: .init(location: .init(x: 2, y: 1.5)),
                                  color: "#27C8AB"))
        design.nodes.append(.init(name: "Floor", kind: .plane,
            pose: .init(location: .init(z: -1.01), scale: .init(x: 12, y: 12, z: 1)), color: "#414455"))
        let asset = ImportedAsset(name: "Shapes in Motion", kind: .video, originalPath: "")
        let session = BlenderEditorSession(asset: asset, design: design, frame: 1)
        session.cameraView = true
        let original = try #require(session.camera?.pose)
        let host = NSHostingView(rootView: BlenderEditorViewer(session: session))
        let size = NSSize(width: 960, height: 612)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.setContentSize(size)
        window.center()
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        let center = NSPoint(x: size.width / 2, y: size.height / 2)

        func mouse(_ type: NSEvent.EventType, offset: CGFloat = 0, flags: NSEvent.ModifierFlags = []) throws {
            let event = try #require(NSEvent.mouseEvent(with: type,
                location: NSPoint(x: center.x + offset, y: center.y + offset / 2), modifierFlags: flags,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1))
            window.sendEvent(event)
        }
        func key(_ type: NSEvent.EventType, _ text: String, _ code: UInt16) throws {
            let event = try #require(NSEvent.keyEvent(with: type, location: center, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
            window.sendEvent(event)
        }

        try mouse(.leftMouseDown)
        try mouse(.leftMouseUp)
        let stage = try #require(window.firstResponder as? SCNView)
        let camera = try #require(stage.pointOfView?.camera)
        let initialFOV = camera.fieldOfView
        try await capture(window, as: "camera")

        // Send a single key-down. Continued movement must not depend on macOS key repeat.
        try key(.keyDown, "w", 13)
        let firstStep = session.camera?.pose.location
        try await wait { session.camera?.pose.location != firstStep }
        try key(.keyUp, "w", 13)
        let released = session.camera?.pose
        try await Task.sleep(for: .milliseconds(100))
        #expect(session.camera?.pose == released)
        session.undo()
        #expect(session.camera?.pose == original)

        try key(.keyDown, "d", 2)
        try await wait { session.camera?.pose.location != original.location }
        try #require(window.makeFirstResponder(nil))
        let unfocused = session.camera?.pose
        try await Task.sleep(for: .milliseconds(100))
        #expect(session.camera?.pose == unfocused)
        session.undo()

        for flags: NSEvent.ModifierFlags in [[], .shift] {
            try mouse(.leftMouseDown, flags: flags)
            try mouse(.leftMouseDragged, offset: 12, flags: flags)
            try mouse(.leftMouseDragged, offset: 24, flags: flags)
            try mouse(.leftMouseUp, offset: 24, flags: flags)
            let moved = try #require(session.camera?.pose)
            if flags.contains(.shift) {
                #expect(moved.location != original.location)
                #expect(moved.rotation == original.rotation)
            } else {
                #expect(moved.rotation.x != original.rotation.x)
                #expect(moved.rotation.z != original.rotation.z)
                #expect(moved.location == original.location)
            }
            session.undo()
            #expect(session.camera?.pose == original)
        }

        func scroll(_ lines: Int32) throws {
            let wheel = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1,
                                             wheel1: lines, wheel2: 0, wheel3: 0))
            stage.scrollWheel(with: try #require(NSEvent(cgEvent: wheel)))
        }
        try scroll(3)
        try await wait { camera.fieldOfView < initialFOV }
        let zoomed = try #require(session.camera?.pose.lens)
        #expect(zoomed > original.lens)
        try await capture(window, as: "camera-zoom")
        try scroll(-3)
        try await wait { (session.camera?.pose.lens ?? zoomed) < zoomed }

        let beforeKey = try #require(session.camera?.pose.lens)
        try key(.keyDown, "=", 24)
        try await wait { (session.camera?.pose.lens ?? beforeKey) > beforeKey }
        try key(.keyUp, "=", 24)
        let afterKey = try #require(session.camera?.pose.lens)
        try key(.keyDown, "-", 27)
        try await wait { (session.camera?.pose.lens ?? afterKey) < afterKey }
        try key(.keyUp, "-", 27)
        try session.design.validate()
    }

    private func wait(until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(16))
        }
        try #require(condition())
    }

    // Capture only this test window, including the Metal-backed SceneKit viewport.
    private func capture(_ window: NSWindow, as name: String) async throws {
        guard let path = ProcessInfo.processInfo.environment["BLENDER_CAMERA_SCREENSHOTS"] else { return }
        try await Task.sleep(for: .milliseconds(300))
        let content = try await SCShareableContent.currentProcess
        let target = try #require(content.windows.first { $0.windowID == window.windowNumber })
        let config = SCStreamConfiguration()
        config.width = Int(window.frame.width)
        config.height = Int(window.frame.height)
        config.ignoreShadowsSingleWindow = true
        config.showsCursor = false
        let image = try await SCScreenshotManager.captureImage(
            contentFilter: SCContentFilter(desktopIndependentWindow: target), configuration: config)
        let data = try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        let directory = URL(filePath: path)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: directory.appending(path: name + ".png"))
    }
}
