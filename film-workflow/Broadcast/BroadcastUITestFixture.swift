#if DEBUG
import AppKit
import Foundation

/// Open a deterministic, file-only desk without requesting capture permissions.
@MainActor enum BroadcastUITestFixture {
    static func openIfRequested() {
        let process = ProcessInfo.processInfo
        guard process.arguments.contains("-uiTesting"),
              let path = process.environment["RXFILM_BROADCAST_UI_TEST_ROOT"] else { return }
        let root = URL(fileURLWithPath: path, isDirectory: true)
        let url = root.appendingPathComponent("Summit Cup.flowcycut")
        let controller = ProjectDocumentController.shared
        do {
            if !FileManager.default.fileExists(atPath: url.path) {
                let project = try controller.createDocument(at: url, mode: .streaming)
                var show = try makeShow(in: project)
                show.output.recordingFolder = root
                // The open document edits a staging copy, not the package on disk.
                try show.save(to: project.storage.packageURL)
            }
            controller.requestOpen(url)
        } catch {
            try? error.localizedDescription.write(to: root.appending(path: "fixture-error.txt"), atomically: true, encoding: .utf8)
        }
    }

    static func makeShow(in project: ProjectDocument) throws -> BroadcastShow {
        let path = try project.storage.saveImage(testCard(), fileExtension: "png")
        let image = BroadcastSource(name: "Arena", kind: .image, locator: path)
        let title = try project.storage.saveImage(BroadcastGraphics.namePlate("Alex Rivera"), fileExtension: "png")
        let plate = BroadcastSource(name: "Alex Rivera", kind: .image, locator: title,
                                    frame: BroadcastSource.lowerThird, entry: .slide, exit: .fade)
        let scene = BroadcastScene(name: "Gameplay", sources: [image])
        var second = scene.duplicate(named: "Close-up")
        second.sources[0].crop = CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
        return BroadcastShow(scenes: [scene, second], staged: [plate])
    }

    // A synthetic pitch makes cropping and graphic placement visible without
    // requiring a game, camera, account or permission prompt on the test Mac.
    private static func testCard() throws -> Data {
        let image = NSImage(size: NSSize(width: 1280, height: 720))
        image.lockFocus()
        NSGradient(starting: NSColor(srgbRed: 0.04, green: 0.18, blue: 0.29, alpha: 1),
                   ending: NSColor(srgbRed: 0.06, green: 0.46, blue: 0.48, alpha: 1))?.draw(in: NSRect(origin: .zero, size: image.size), angle: 45)
        NSColor.white.withAlphaComponent(0.4).setStroke()
        for rect in [NSRect(x: 64, y: 54, width: 1152, height: 612), NSRect(x: 64, y: 206, width: 152, height: 308),
                     NSRect(x: 1064, y: 206, width: 152, height: 308)] {
            NSBezierPath(rect: rect).stroke()
        }
        NSBezierPath(ovalIn: NSRect(x: 526, y: 246, width: 228, height: 228)).stroke()
        NSBezierPath.strokeLine(from: NSPoint(x: 640, y: 54), to: NSPoint(x: 640, y: 666))
        for i in 0..<2 {
            let color: NSColor = i == 0 ? .systemOrange : .systemCyan
            color.setFill()
            for (x, y) in [(115,360), (284,222), (322,450), (515,152), (516,516), (605,383), (764,304)] {
                let point = NSPoint(x: i == 0 ? x : 1280 - x, y: i == 0 ? y : 758 - y)
                NSBezierPath(ovalIn: NSRect(x: point.x - 15, y: point.y - 15, width: 30, height: 30)).fill()
            }
        }
        NSColor.white.setFill()
        NSBezierPath(ovalIn: NSRect(x: 631, y: 351, width: 18, height: 18)).fill()
        image.unlockFocus()
        guard let data = image.tiffRepresentation,
              let png = NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:])
        else { throw CocoaError(.fileWriteUnknown) }
        return png
    }
}
#endif
